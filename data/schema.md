# Database guide

A plain-English map of the Supabase database. It describes structure only, never amounts (CLAUDE.md, "What lives where"). The SQL is in `infra/migrations/`.

## The layers

Each layer reads only from the layers above it, so a bad night of Era data can be thrown away and pulled again without touching anything a person confirmed.

| Schema | Holds | Written by |
| --- | --- | --- |
| `raw` | Exactly what Era sent | The nightly pull (`ingest`) |
| `ref` | What James or Katelyn told us is true | The interview, in Claude Code, and `update_bill` |
| `ledger` | Payments, stated balances, adjustments. Append-only | Named actions only |
| `knowledge` | Proposed matches, open questions, life events | The matcher proposes, actions decide |
| `calc` | Bill cycles, cash projection, debts, the briefing | SQL functions (Block E). Never edited |
| `actions` | The named write functions. No tables | Migrations only |
| `mcp` | `run_query`, which the MCP's `query` tool uses. No tables | Migrations only |

## raw

- **`pull_runs`**: one row per pull, with its kind (full, nightly, manual), status (running, ok, partial, failed), date window, counts and error. Only one pull can be running at a time. A missing or failed night shows up in the briefing.
- **`era_accounts`**, **`era_recurring`**: Era's records, kept as the full JSON Era sent. The recurring list is replaced whole on each pull.
- **`era_transactions`**: one row per Era transaction id, with the full JSON plus `amount` (negative is money out), `occurred_on`, `pending` and `merchant`. When Era stops returning a transaction, `removed_at` is set. Nothing is deleted.
- **`era_balances`**: a new row each pull (`current`, `available`, `as_of`), so history is kept.
- **`era_balance_history`**: the last balance Era recorded for an account in each month before the nightly pull began (Jun to Oct 2026), loaded once from Era's balance series. Recorded balances only: a month with no new reading is left out, and nothing is estimated.

The pull writes only through functions in `raw`: `start_pull` (takes the lock; a run stuck for 30 minutes is closed as failed), `ingest_accounts`, `ingest_balances`, `ingest_transactions` (upserts by Era id and counts new, changed and unchanged; an account Era didn't list gets a stub row with `{"unlisted": true}`), `mark_removed`, `replace_recurring` and `finish_pull` (merges its counts and error with anything the calc refresh wrote). `next_full_month` says which month the history load does next, and `is_midnight_eastern` decides which of the two nightly schedule times runs. The function is described in `infra/functions/era-pull/README.md`.

Claude's read role can read `raw` (to look up transactions and balances) but never write it.

## ref

Every row has `valid_from` and `valid_to`. A change closes the old row and adds a new one, so nothing is overwritten. Each thing has a short stable key (for example `phone`) shared by all its versions. The `current_*` views show the rows in effect today.

- **`people`**: `james`, `katelyn`.
- **`accounts`**: an Era account mapped to a name, an owner (a person or `joint`), a kind (checking, savings, card, loan, retirement, investment) and a role in words. `connection` says how it reaches us: `era` (it should come through Era; with no Era account yet, it's still to connect) or `manual` (tracked by hand: people tell us the balance). `overdraft_buffer` is how far below $0 the bank lets it go before charging a fee (0 means any dip counts); the briefing uses it to decide RED or YELLOW. This is the running list of accounts that should be connected.
- **`bills`**: name, amount, fixed or variable, tolerance, the account it's paid from, autopay, and a schedule. A card bill also names the card it pays down (`pays_account_key`), so a payment into that card from any account can match it. The schedule is a cadence plus what that cadence needs:
    - `monthly`: a due day.
    - `every_other_month`, `quarterly`, `semiannual`, `annual`: a due day and one known due date.
    - `weekly`, `biweekly`: one known due date.
    - `every_n_weeks`: one known due date and how many weeks apart (`every_weeks`, for example 6).
    - `per_paycheck`: the income source (`income_key`) whose pay dates it falls on.

  Every other field except tolerance, note, `pays_account_key`, `category` and `basic_necessity` is required. A field nobody knows becomes an open question, never a guess (rule 6).

  Two tags, set by James (null until tagged):
    - `category`: housing, utilities, debt, insurance, kids, health, food, car, subscriptions or household (the list in use; a new one is a lowercase word or two).
    - `basic_necessity`: true when the bill counts toward a month of basic necessities for the Emergency Fund ladder ([strategy/on-track.md](../strategy/on-track.md)).
- **`bill_aliases`**: names a bill shows up as in transactions.
- **`bill_cycle_notes`**: a change to one cycle of a bill (a new date in the same month, one cycle's amount, or no bill this cycle), by the cycle's normal `due_on`, with who said it and why. Never changed; the latest for a cycle wins ([note_bill_cycle](../tools/note_bill_cycle.md)). `bills.card_fee` is retired: every bill takes smaller same-merchant charges with it.
- **`debts`**: the account, APR (percent), minimum payment, promo end date and payoff priority (1 goes first). `in_payoff_plan` is false for a debt the written plan keeps outside the avalanche. `payment_bill_key` names the bill that pays the debt on a schedule when it pays more than the minimum (the truck's per-paycheck payment), so the payoff plan counts it.
- **`debt_buckets`**: the parts of a debt's balance that have their own terms, copied from a statement. One row per part: `kind` (`deferred_interest`: no interest if paid in full by `ends_on`, else back interest at `apr`; `zero_apr`: 0% until `ends_on`, then `apr`; `reduced_apr`: charged `apr` until paid off, no end date), `amount`, `apr`, `ends_on`, `deferred_interest` (back interest built up so far on a deferred-interest promo) and `as_of` (the statement date). The rest of the balance is at the debt's APR. A debt with parts ignores `debts.promo_end_on`.
- **`debt_promos`**: retired 2026-11-15, replaced by `debt_buckets`. Kept for history; nothing reads it.
- **`income_sources`**: person, amount, cadence (monthly or biweekly), one known pay date to count from, and the deposit account. The known pay date is the scheduled one: a pay date on a weekend or bank holiday is paid the bank business day before.
- **`transfers`**: planned moves between the household's own accounts, such as Joint to Bill Pay each payday. Each has a from-account, a to-account, an amount and a schedule, with the same cadences as bills. They move money in the projection but are never bills and never matched.
- **`budget_lines`**: each spending line's name, amount, and period: `paycheck` (resets on each pay date of `income_key`) or `month` (resets on the 1st). `borrows_from` names the line it borrows from when it runs over (Shopping). `tracked` is false for an amount-only line, such as the extra debt payment. How the budget works: [strategy/budget.md](../strategy/budget.md).
  `carry_from` is the first month a monthly line keeps what it didn't spend (null: it resets), and `kept_in_account_key` is the savings account that holds that money. A new version must copy both.
  `personal_account_key` names the Personal account a fun money line belongs to. `counts_from_personal` is false for Shopping: a purchase sorted there from a Personal account counts as that person's fun money.
- **`merchant_memory`**: what each merchant is, for the budget. `pattern` is the merchant name in lower case and matches a name that holds it as whole words (the longest match wins). `line_key` null with `follow_category` false means not budget spending (a bill); `follow_category` means the merchant sells many kinds of things, so Era's category decides. `source`: `seeded` (from the old rules and past charges, 2026-11-24), `answer` (a person said so, `set_by`) or `guess` (`confirmed` false: Claude's guess, used only when Era's category gives nothing). `account_key`, when set, makes the row apply only to charges on that account, ahead of the same merchant's row without one (Sam's Club on the Chase card 8115 is Fuel). How sorting works: [tools/sort_spending.md](../tools/sort_spending.md).
- **`category_map`**: Era category, by its `category_key` (so a rename keeps working), to a budget line. `line_key` null means not budget spending. A line from here is a guess until someone confirms the merchant.
- **`budget_rules`**: retired 2026-11-24, replaced by `merchant_memory`, `category_map` and `knowledge.sort_answers`. Kept for history; nothing reads it.
- **`api_keys`**: each key's name, scope and expiry date. Never the key itself. `current_api_keys` adds `days_left`.

## ledger

Append-only. A trigger refuses every update, delete and truncate, even from the owner.

- **`payments`**: a bill is paid only when a row here says so (rule 4). Each has the bill, the month it covers, the due date it pays (`due_on`), amount, date, the Era transaction, and who confirmed it. Week-based and per-paycheck bills pair on the due date; the others pair on the month.
- **`balance_statements`**: a balance someone stated. It beats Era until Era reports a newer one (rule 3).
- **`adjustments`**: named in the design without detail. No action writes here yet.
- **`voids`**: cancels exactly one row above, with a reason. The original stays. The `*_effective` views leave voided rows out.

## knowledge

- **`proposed_matches`**: a transaction paired with a bill and a month, with a score and a reason. For a card bill the transaction can be the payment received on the card, so it matches whichever account sent it; only one side of a transfer is proposed. A smaller charge from the same merchant, on the same account, within 2 days goes with the bigger one when it's fee-sized (at most 10% and $10) or the bill doesn't add up without it (a split payment); any other is its own purchase. One that goes with it: its proposal names them, and one that shows up after the bill is confirmed gets its own proposal for the same month. Status is pending, ambiguous (two bills tied), confirmed or rejected. A pairing can be proposed only once, so the matcher never brings a rejected one back; only `reopen_match` (a person saying the rejection was a mistake) does.
- **`open_questions`**: a question for a person, or `new_context` parked from claude.ai to be filed in the repo later (rule 22).
- **`chat_notes`**: a note a chat saved as it happened, with who said it, the kind (correction, decision, fact, feedback, confusion), what was said, what the chat had answered, and whether it's `new` or `reviewed`. Only the review fields can change ([log_note](../tools/log_note.md)).
- **`sort_answers`**: every sorting answer, never changed: `one_charge` (a person's word on one charge; the latest wins; no person means it was kept as the old rules sorted it at the 2026-11-24 switch), `merchant` (what a merchant is, also written to `ref.merchant_memory`), `guess` (Claude's guess) or `skip` (not asked again).
- **`life_events`**: date, title, amount and the path of its story file in `life/`.
- **`action_calls`**: every named action and what it returned. It makes a repeated call harmless.
- **`tool_calls`**: every finance MCP tool call: the tool, the person, ok or error, and how long it took (F5).
- **`era_rule_previews`**: each `create_era_rule` preview: the exact rule, its summary, and whether it was sent, created or failed, with Era's answer. A preview expires after 30 minutes and can be sent once.

## calc

Rebuilt by `refresh_all()` after every pull and every named action. Never edited. How each number is made, and the defaults used, are in [calculations.md](calculations.md).

- **`bill_cycles`**: each bill on each due date, with its due month, cadence, expected amount and status (paid, pending match, not seen yet or late). `due_on` and `expected_amount` include any one-cycle note, shown in `cycle_note`; a skipped cycle isn't listed. Month-based bills have one a month; week-based and per-paycheck bills can have several.
- **`account_balances`**: the balance each account's numbers start from, whether it came from Era or a person, and whether it's older than 3 days.
- **`cash_projection`**: each checking and savings account for 60 days: opening, money in, money out, closing, below zero, and what moved that day.
- **`debt_snapshot`**: each debt's balance, APR, minimum, estimated monthly interest, promo end and payoff priority, and its balance split into parts (`ref.debt_buckets`): `promo_balance`, `reduced_apr_balance`, `full_apr_balance`, `deferred_interest_at_risk`, each part in `parts`, and the split in one sentence in `parts_text`.
- **`debt_parts`** (a view): one row per part of each debt from the snapshot, with its amount, the rate it's charged now, its monthly interest, end date, days left and back interest. Quote this, never a note, when someone asks how a card's balance is split.
- **`briefing`**: one row: today's date, how old the numbers are, the next income, a level and a list of RED, YELLOW and GREEN items.
- **`connection_status`**: the connection list checked against what Era last sent. One row per current account, with a status: `ok` (data in the last 3 days), `stale` (Era lists it, but its data is older), `gone_from_era` (Era stopped listing it, or shows it disconnected or hidden), `to_connect`, `manual`, or `not_tracked` (Era has it, but `ref.accounts` doesn't). `era_archived` is Era's own flag: Era archives a connection after about 30 days with no new data, which takes it out of the main view in Era.
- **`bill_monthly`** (a view): each current bill's amount as a monthly figure, by cadence (a per-paycheck bill follows its income's cadence; a variable bill uses its expected amount), with its tags.
- **`emergency_fund_status`** (a view): one row with the Emergency Fund balance against 1, 3 and 6 months of basic necessities: the bills tagged `basic_necessity` plus the Food, Animals and Fuel budget lines, as monthly figures. `untagged_bills` counts bills not tagged yet, which are left out, so the figure is complete only when it is 0. `rung_reached` is 0, 1, 3 or 6. `balance` is emergency money only: the whole account (`account_balance`) less what belongs to budget lines kept there (`set_aside`).
- **`budget_status(today)`** (a function): each budget line in the period that contains today, with spent, left, what other lines borrowed from it, and what's left after that. Default today is Eastern. A carry-over line's `amount` is this month's amount plus what earlier months left. A period that has ended keeps the amount in effect on its last day.
- **`budget_carry_over(today)`** (a function): each carry-over line this month: `monthly_amount`, `carried_over`, `spent`, `left`, and the account that holds it. An overspent month borrows from Shopping, and the next one starts from zero.
- **`savings_set_aside(today)`** (a function): how much of a savings account belongs to those lines, in total and by line. Worked out from the plan and the spending, so it can differ from the bank for a few days when money is spent before it's moved back.
- **`spending_sorted(from, to)`** (a function): each spending transaction between two dates, the budget line it counts against, `sorted_by` (`you`, `memory`, `category`, `guess` or `none`) and `guessed` (true for the last three). Leaves out transfers, card and loan payments, money in, and anything that is or may be a bill payment.
- **`budget_spending(from, to)`** (a function): the same without the labels.
- **`sort_questions(today)`** (a function): one row per merchant whose spending in the last 35 days is still a guess, biggest first: the guess, why (Era's category, Claude's earlier guess, or nothing to go on; and whether a Personal account was the hint), how many charges, the total and their transaction ids. Skipped merchants are left out. The briefing shows it as the GREEN `sort_questions` item.
- **`paycheck_plan(today, days)`** (a function): each pay date from the current one through the next 45 days, with what it funds (per-paycheck transfers, bills and budget lines) and what's left of the check.
- **`payday_plan(today)`** (a function): one plan for the paycheck on today or the next pay date, through the day before the following income: incomes and transfers that day, every unpaid bill from a checking or savings account due through the stretch (late and past-due first) with the paying account's running balance if all are paid on payday, the paycheck budget set-asides, and what's left per account. The briefing shows it as the `payday_plan` item from two days before a pay date.
- **`debt_payoff_plan(today, extra)`** (a function): each debt in plan order, with its payoff month and interest when minimums plus the extra debt line roll from one debt to the next.
- **`balance_history`** (a view): one row per account per day that has a real balance, for charts over time: a balance a person stated, else the nightly pull's last read that day (New York time), else Era's month-end history (`raw.era_balance_history`, dated the month's last day). `source` says which. Days with no reading are left out, so a chart steps from one reading to the next. Card and loan balances are amounts owed.
- **`refresh_runs`**: every refresh, and whether it worked. A failed one keeps the previous numbers.

`what_if(changes)` is a read-only function on top of these.

## Named actions

The MCP's action tools call these and nothing else. Each one needs a person (`james` or `katelyn`), checks its input, writes in one transaction and returns the new row. Bad input is refused with a plain sentence and nothing is written. The same call again within 10 minutes returns the first result instead of writing twice.

| Action | What it does |
| --- | --- |
| `confirm_match` | Turns a proposed match into a payment, closes other proposals for that transaction, and can add the merchant name as an alias |
| `reject_match` | Dismisses a proposed match for good |
| `record_balance` | Logs a balance someone stated, then re-runs the numbers |
| `log_life_event` | Adds a dated event, with an optional amount and story file |
| `update_bill` | Changes a bill by closing the old row and adding a new one. Also creates a new bill, or ends one |
| `void_entry` | Voids a payment, balance statement or adjustment with a reason. Voiding a confirmed match also rejects that pairing |
| `log_question`, `answer_question` | Parks a question or new context, and answers it |
| `log_note` | Saves a chat note: a correction, decision, fact, feedback or confusion |
| `stage_era_rule`, `claim_era_rule`, `finish_era_rule` | The two steps of `create_era_rule`: store the previewed rule, claim it once for sending, record Era's answer |
| `log_tool_call` | Writes `knowledge.tool_calls` |

Changes to debts, income and key expiry dates are made in Claude Code for v1.

## Who can do what

| Role | Can | Used by |
| --- | --- | --- |
| `ingest` | Write `raw`, run `refresh_all()` | The nightly pull |
| `assistant_read` | Read `raw`, `ref`, `ledger`, `knowledge`, `calc`, run `what_if()` | Every conversation, through the MCP |
| `assistant_act` | Run the named actions, nothing else | The MCP's action tools |
| owner | Everything | Migrations, in Claude Code with James present |

Row security is on for every table. The public API roles get nothing. The three roles have no login. The finance MCP reaches them with `SET LOCAL ROLE` inside each tool's transaction (reads also run read-only). The MCP's `query` tool runs its SQL inside `mcp.run_query`, owned by `assistant_read`, where switching role is refused. Details: `infra/functions/finance-mcp/README.md`.

## Tests

`infra/tests/run` checks the rules above: the ledger refuses changes, each role can do only its job, a void adds a row, `update_bill` keeps the old row, and a duplicate call doesn't write twice. Files 06 to 09 check the calculations on made-up data: a normal month, a short month, a variable bill, a tie between two bills, a stated balance that beats Era, a month with no income, what-if, and a failed refresh. Every test rolls back, so it is safe to run against the live project. The `db-tests` GitHub Action runs them on every pull request that touches the migrations.
