---
name: bigbooks
description: "Use when the user wants to work with their BigBooks books: accounts and balances, transactions, bank and brokerage reconciliation, investments, reports, spending statistics, subscriptions and upcoming bills, budgets, month-end review, debt payoff, cash forecasts and long-range financial scenarios. Covers choosing whose books are acting, finding the right tool, reading before writing, and what to do when a call is refused."
---

# BigBooks

BigBooks holds the signed-in user's books: accounts, transactions (journals), budgets, reports, bank and brokerage connections, and financial plans. Every tool works only on the books of the signed-in user and the parties they manage.

## Ground rules

- Start with `get_acting_party`. It names the party whose books the tools act on, and it starts as the signed-in user's own party.
- When the user manages several parties (`get_party_members` lists them) and it is unclear whose books a request means, ask before reading totals or changing anything.
- Call `set_acting_party` only when the user asks to work on another party's books or agrees to, and say which party is acting afterwards.
- Read before you write: look up the account, journal, budget or scenario before changing it.
- Confirm with the user before calling any tool marked destructive; those replace, archive or delete existing data.
- Reuse the ids the tools return. Never guess or construct an id.
- Use names exactly as the tools return them.
- BigBooks records and plans; it never moves money.

## What you can do

Each tool's own description says what it takes and returns; this is the map of which tool covers what.

- **Whose books.** `get_acting_party`, `get_party_members` (the parties the user manages), `get_party_managers` (who manages this one) and `set_acting_party`.
- **Accounts.** Find accounts with `search_accounts` (by name) or `get_accounts` (by type); see balances on a date with `get_account_balances`, activity over a period with `get_account_activity_summary`, and one account's register with `get_account_register`. Add or edit an account with `create_account` (the types are in `get_account_types`), set a balance to what the bank shows with `adjust_balance`, link a loan to the asset that secures it with `set_account_collateral`, and retire an account with `archive_account`.
- **Transactions.** Find them by merchant or payee with `search_journals`, by date and amount with `search_entries`, by tag with `search_journals_by_tag`, or page through a period with `paginate_journals`; open one with `get_journal`, and list what the bank has not posted yet with `get_pending_entries`. Record one with `create_simple_journal` (one account against one category) or `upsert_journal` (more entries, or an edit). Change a transaction's category with `recategorize_journal`, every transaction from a merchant with `recategorize_journals`, and rename merchants with `update_merchant`. Tag with `tag_journal` (existing tags from `search_tags` or `get_all_tags`), and split, merge or archive with `split_journal`, `merge_journals` and `archive_journal`.
- **Bank and brokerage connections.** `get_connected_bank_accounts`, `search_bank_accounts` and `get_bank_connection_details` show each connection with the bank's balance beside the books'; `get_problematic_bank_connections` lists the ones that need attention. Connecting a bank or signing in to it again is not done through these tools. Reconciling is its own workflow below.
- **Investments.** `get_investment_holdings` for positions and values, `search_investment_transactions` for buys, sells, dividends and fees.
- **Reports.** `get_income_statement` for a period, `get_balance_sheet` on a date and `get_balance_sheets` for net worth over time, `paginate_cash_flows` for money in and out by category and period, `paginate_period_totals` for each account per period, and `paginate_account_balances` for an account's average balance per period.
- **Statistics and trends.** `get_expense_statistics`, `get_revenue_statistics`, `get_asset_statistics`, `get_liability_statistics` and `get_equity_statistics` by type, `get_merchant_statistics` for one merchant and `get_account_statistics` for one account.
- **Subscriptions and bills.** `get_recurring_merchants` lists subscriptions and recurring bills, `audit_subscriptions` finds price changes, lapsed subscriptions and the same service billed on two accounts, and `get_upcoming_bills` is the calendar of what is due. When a charge recurs too seldom to be detected (an annual premium), `declare_recurrence` says so; `list_recurrence_declarations` and `withdraw_recurrence_declaration` review and take one back.
- **Budgets.** `get_budget_performance` and `get_month_end_projection` (see the workflows below). Set a category's budget with `save_category_budget`, fill a period's budgets from what each category did the period before with `autofill_budgets`, and remove one with `delete_budget`. `search_budget_categories`, `paginate_budget_categories` and `paginate_budget_amounts` list categories and budgeted amounts.
- **Cash forecast.** `get_cash_forecast` projects every balance over the coming days from the books. `forecast_cash_what_if` lays flows the user describes over that projection for one run, without saving them. A transaction the user knows is coming (a tax bill, a bonus) is recorded with `save_planned_transaction`, and the forecasts and the bill calendar then carry it; `list_planned_transactions` and `delete_planned_transaction` review and remove them.
- **Debt and loans.** `plan_debt_payoff` (see Debt payoff below), and `amortize` for any loan's payment, total interest and schedule, real or hypothetical.
- **Long-range scenarios.** `list_scenarios`, `save_scenario` (a save replaces the whole scenario, so read it first), `copy_scenario` for a variation and `delete_scenario`. `run_scenario`, `compare_scenarios`, `simulate_scenario` (many possible market paths) and `get_scenario_ledger` (what produced an account's projection). The people a plan is dated by: `list_planning_persons`, `save_planning_person`, `delete_planning_person`. Inflation, return, income growth and tax assumptions: `get_planning_assumptions` and `save_planning_assumptions`.
- **Documents.** `list_documents` and `read_document` read files the user attached in BigBooks and documents saved earlier; `create_document` saves a report or summary, only when the user asks to keep one.
- **Remembered facts.** `remember_fact` only when the user asks BigBooks to remember something; `list_facts` and `forget_fact` review and remove them.
- **Arithmetic.** `calculate` does decimal arithmetic on money exactly; use it rather than working out totals yourself.

## Month-end review

1. `get_month_end_projection` for where the month is landing.
2. `get_income_statement` for the month and `get_balance_sheet` as of its end.
3. `get_pending_entries` for what has not posted yet.
4. `find_unusual_journals` for transactions whose amount is unusual for their category.
5. `get_upcoming_bills` for what is due next.

Summarize what changed, what needs attention, and what the user could do about it.

## Budget check

Use `get_budget_performance` for the period the user names to see each category's budget, actual and variance. `search_journals` searches by merchant or payee name, not by category: use it to show what was spent at a merchant the user names, or one that stands behind a category that is over budget.

## Debt payoff

Use `get_liability_statistics` for what is owed by type of debt and how it is trending. Then use `plan_debt_payoff`, which reads each debt's balance, APR and payment from the books and runs the minimum-only, avalanche (highest APR first) and snowball (smallest balance first) strategies side by side; compare them. State the extra monthly amount the plan used, and name any debt it skipped for missing terms so the user can add them.

## Compare scenarios

Use `list_scenarios` to see what exists, `compare_scenarios` to set two or more side by side, measured against the first, and `run_scenario` to run one or more and see whether each goal is funded. `get_cash_forecast` takes no scenario: it projects the account balances from the books alone over the coming days, for when the user asks about near-term cash. Point out the differences that matter, not every number.

## Reconcile an account

When the user says the books and the bank disagree, or asks why a balance is off:

1. `reconcile_bank_account` for a bank, card or loan account (`reconcile_investment_account` for a brokerage or retirement account). It sets the bank's balance beside the books' and explains the difference; do not ask the user for a statement.
2. Read `likelyMatches` first. Each pairs a bank row the books seem to miss with an entry the bank seems not to report; it is almost always one transaction whose link was lost. Link the pair with `link_bank_transaction` (`link_investment_transaction` for a brokerage) rather than booking the row or archiving the entry.
3. For what remains, book a transaction the books really miss with `create_simple_journal` or `upsert_journal`, and correct an amount with `upsert_journal`. Ask before archiving an entry the bank never reported: it may be a real transaction entered by hand. Use `adjust_balance` only when the user wants the balance set without fixing transactions.
4. `get_bank_transactions` or `get_investment_transactions` show the institution's own feed line by line when more detail is needed.

## Clean up transactions

- `find_duplicate_journals` groups possible duplicates by kind. Only a double-booked group records one transaction twice: fold it with `merge_journals`, or archive the copy no bank feed stands behind. Two equal charges the bank reported separately are both real; keep them.
- Card payments or transfers whose two sides sit in different transactions: `check_transfer_pairs` finds them, show the user what it would pair, and on their confirmation `repair_transfer_pairs` puts each pair in one transaction.
- `find_unusual_journals` for amounts out of line with their category, and `recategorize_journal` or `recategorize_journals` when a category is wrong.
- `audit_subscriptions` for subscriptions that went up, lapsed or are billed twice.

## When a call is refused

A read-only or suspended subscription, the per-minute call limit, and a lost acting-party choice come back as tool errors. Relay the message to the user, do not retry in a loop, and do not suggest plans or prices. A lost acting-party choice means the party chosen with `set_acting_party` is no longer available, and every other tool is refused until the choice is replaced, so do not call them to check. Once the user agrees, call `set_acting_party` with another party they name, or with no party to return to their own books.
