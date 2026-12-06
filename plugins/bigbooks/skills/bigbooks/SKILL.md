---
name: bigbooks
description: "Use when the user wants to work with their BigBooks books: account balances, transactions, budgets, month-end review, debt payoff, financial scenarios and cash forecasts. Covers choosing whose books are acting, reading before writing, and what to do when a call is refused."
---

# BigBooks

BigBooks holds the signed-in user's books: accounts, transactions (journals), budgets, reports and financial plans. Every tool works only on the books of the signed-in user and the parties they manage.

## Ground rules

- Start with `get_acting_party`. It names the party whose books the tools act on, and it starts as the signed-in user's own party.
- When the user manages several parties (`get_party_members` lists them) and it is unclear whose books a request means, ask before reading totals or changing anything.
- Call `set_acting_party` only when the user asks to work on another party's books or agrees to, and say which party is acting afterwards.
- Read before you write: look up the account, journal, budget or scenario before changing it.
- Confirm with the user before calling any tool marked destructive; those replace, archive or delete existing data.
- Reuse the ids the tools return. Never guess or construct an id.
- Use names exactly as the tools return them.
- BigBooks records and plans; it never moves money.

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

## When a call is refused

A read-only or suspended subscription, the per-minute call limit, and a lost acting-party choice come back as tool errors. Relay the message to the user, do not retry in a loop, and do not suggest plans or prices. A lost acting-party choice means the party chosen with `set_acting_party` is no longer available, and every other tool is refused until the choice is replaced, so do not call them to check. Once the user agrees, call `set_acting_party` with another party they name, or with no party to return to their own books.
