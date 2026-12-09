-- Balance history (James, 2026-11-25: "start a new table for tracking balances, so we can have a
-- line chart that shows card balances over time realistically"). Open question 12.
--
-- raw.era_balances already keeps every balance the nightly pull reads, but only since the pull
-- began (Nov 8-11, 2026). Era itself kept the balances its providers reported from Jun 23, 2026.
-- This adds:
--
--   raw.era_balance_history  the last balance Era recorded for an account in each month before
--                            the pull began, loaded once from Era's balance series. Recorded
--                            balances only: a month Era recorded nothing new in is left out,
--                            and nothing is estimated or worked back from transactions.
--   calc.balance_history     a view: one row per account per day that has a real balance,
--                            from three places, best first: a balance a person stated
--                            (ledger), the nightly pull (the last read that day, New York
--                            time), then the month-end history above. Days with no reading
--                            are left out; a chart steps from one reading to the next.
--
-- Additive: one table, one view. No DROP statements.

create table raw.era_balance_history (
  era_account_id  text not null references raw.era_accounts (era_account_id),
  month           date not null check (month = date_trunc('month', month)::date),
  balance         numeric(12, 2) not null,
  source          text not null default 'era_balance_series' check (source in ('era_balance_series')),
  loaded_at       timestamptz not null default now(),
  primary key (era_account_id, month)
);
comment on table raw.era_balance_history is
  'The last balance Era recorded (provider-reported, never estimated) for an account in each month before the nightly pull began keeping raw.era_balances. Loaded once from Era''s balance series. A month with no new reading is left out.';

alter table raw.era_balance_history enable row level security;
revoke all on raw.era_balance_history from anon, authenticated, public;
grant select, insert, update on raw.era_balance_history to ingest;
grant select on raw.era_balance_history to assistant_read;
create policy ingest_writes on raw.era_balance_history for all to ingest using (true) with check (true);
create policy assistant_reads on raw.era_balance_history for select to assistant_read using (true);

-- The view maps replaced Era account ids (raw.era_account_replacements) like calc.spending_sorted
-- does, and runs with the reader's rights, so the read role needs to see that mapping.
grant select on raw.era_account_replacements to assistant_read;
do $$
begin
  if not exists (select 1 from pg_policy where polrelid = 'raw.era_account_replacements'::regclass
                                           and polname = 'assistant_reads') then
    create policy assistant_reads on raw.era_account_replacements for select to assistant_read using (true);
  end if;
end
$$;

create view calc.balance_history with (security_invoker = true) as
  with acct as (
    select a.account_key, a.era_account_id as era_id from ref.current_accounts a where a.era_account_id is not null
    union all
    select a.account_key, r.old_era_account_id
      from ref.current_accounts a join raw.era_account_replacements r on r.new_era_account_id = a.era_account_id
  ), readings as (
    select s.account_key, (s.as_of at time zone 'America/New_York')::date as on_date, s.balance,
           s.as_of, 'stated'::text as source, 1 as rank
      from ledger.balance_statements_effective s
    union all
    select a.account_key, (b.as_of at time zone 'America/New_York')::date, b.current,
           b.as_of, 'era', 2
      from raw.era_balances b join acct a on a.era_id = b.era_account_id
     where b.current is not null and b.as_of is not null
    union all
    select a.account_key, (h.month + interval '1 month' - interval '1 day')::date, h.balance,
           null, 'era_month_end', 3
      from raw.era_balance_history h join acct a on a.era_id = h.era_account_id
  ), best as (
    select r.*, row_number() over (partition by r.account_key, r.on_date
                                   order by r.rank, r.as_of desc nulls last) as n
      from readings r
  )
  select b.account_key, ca.name, ca.kind, b.on_date, b.balance, b.source, b.as_of
    from best b join ref.current_accounts ca on ca.account_key = b.account_key
   where b.n = 1;

comment on view calc.balance_history is
  'One row per account per day with a real balance: stated by a person, else the nightly pull''s last read that day (New York time), else Era''s month-end history (raw.era_balance_history, dated the last day of the month). Days with no reading are left out. Card and loan balances are amounts owed.';
revoke all on calc.balance_history from anon, authenticated, public;
grant select on calc.balance_history to assistant_read;
