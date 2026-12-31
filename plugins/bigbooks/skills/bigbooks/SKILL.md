---
name: bigbooks
description: "Use when the user wants to work through a multi-step job in their BigBooks books: a month-end review, a budget check, building a budget, debt payoff, comparing scenarios, reconciling an account with its bank or brokerage, or cleaning up duplicate transactions. Covers choosing whose books are acting, reading before writing, and what to do when a call is refused."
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
3. `search_journals` with `pendingOnly` true for what has not posted yet.
4. `find_unusual_journals` for transactions whose amount is unusual for their category.
5. `get_upcoming_bills` for what is due next.

Summarize what changed, what needs attention, and what the user could do about it.

## Budget check

Use `get_budget_performance` for the period the user names to see each category's budget, actual and variance. `search_journals` searches by merchant or payee name, not by category: use it to show what was spent at a merchant the user names, or one that stands behind a category that is over budget. To set budgets, see Build a budget.

## Build a budget

1. `get_budget_performance` for the period the user names, to see which categories already have a budget and what each did.
2. `autofill_budgets` fills the period's budgets from what each category did the period before. It fills in what is missing and replaces nothing; a category with no activity in the period before gets none. Run for a period whose predecessor is still in progress, it budgets from a part period: say so.
3. `save_category_budget` sets or changes one category's budget. It takes the category's account id as `categoryId`; find it with `search_accounts` and `accountTypes` EXPENSE and REVENUE.
4. `get_budget_performance` again, and show the user the budgets that were set.

Ask before replacing a budget the user already set.

## Debt payoff

Use `get_statistics` with `accountType` LIABILITY for what is owed by type of debt and how it is trending. Then use `plan_debt_payoff`, which reads each debt's balance, APR and payment from the books and runs the minimum-only, avalanche (highest APR first) and snowball (smallest balance first) strategies side by side; compare them. State the extra monthly amount the plan used, and name any debt it skipped for missing terms so the user can add them.

## Compare scenarios

Use `list_scenarios` to see what exists, `compare_scenarios` to set two or more side by side, measured against the first, and `run_scenario` to run one or more and see whether each goal is funded. `get_cash_forecast` takes no scenario: it projects the account balances from the books alone over the coming days, for when the user asks about near-term cash. Point out the differences that matter, not every number.

## Reconcile an account

When the user says the books and the bank disagree, or asks why a balance is off, find the account with `search_accounts` and reconcile it with `reconcile_account`. Do not ask the user for a statement. The account's own link decides the result: a bank account and a brokerage account are worked differently.

A bank, card or loan account:

1. `reconcile_account` sets the bank's balance beside the books' and lists what explains the difference.
2. Read `likelyMatches` first. Each pairs a bank row the books seem to miss with an entry the bank seems not to report: almost always one transaction whose link was lost. On the user's confirmation, link the pair with `link_feed_transaction`. Do not book the row and do not archive the entry.
3. Only then deal with what is left in `missingOnBooks` and `extraOnBooks`, following what the tool's result and description say for each kind. Ask before archiving an entry the bank never reported: it may be a real transaction entered by hand.

A brokerage or retirement account:

1. `reconcile_account` on the brokerage account, not on its cash account, which is reconciled through it.
2. Its result for a brokerage has no `likelyMatches`. Before booking any `missingOnBooks` row, check it against `extraOnBooks`: an entry there may already book it. When one does, on the user's confirmation link the two with `link_feed_transaction` instead of booking the row again.
3. A difference left over after the transactions agree can be market movement the books have not posted yet; say so instead of booking an adjustment.

## Clean up duplicates

1. `find_duplicate_journals` groups possible duplicates, and each group has a kind. A `DOUBLE_BOOKED` group is probably one transaction recorded more than once: before merging, check its `journalDates` and show the user the name, amount and dates. Regular repeats, such as rent or a weekly charge, are separate transactions to keep, and two equal purchases a few days apart can be separate too. Once the user confirms which journals are copies, fold only those, each into the journal it copies, with `merge_journals`.
2. In a `BANK_REPORTED` group, two or more transactions are on the same account and the bank reported each of those separately. It is not a double booking: keep them all, and never merge or archive one.
3. A `TRANSFER_HALVES` group is typically the two sides of one transfer sitting in two transactions. Never archive one half; fold the two into one with `merge_journals`. A group of more than two can include sides of other transfers and does not show which belong together, so do not merge it whole. Look it up with `search_journals`, check each pair of its accounts with `check_transfer_pairs`, naming both, then go on as in step 5.
4. A `DIFFERENT_ACCOUNTS` group is separate transactions on different accounts, or one transfer with one side already categorized. It is not a double booking: never archive one.
5. When payments or transfers look paired with the wrong partner, `check_transfer_pairs` shows the right pairing. Show the user what it would pair, and on their confirmation call `repair_transfer_pairs`.

Merging and re-pairing replace the transactions involved, and their ids no longer resolve afterwards: confirm first, and read the result before going on.

## When a call is refused

A read-only or suspended subscription, the per-minute call limit, and a lost acting-party choice come back as tool errors. Relay the message to the user, do not retry in a loop, and do not suggest plans or prices. A lost acting-party choice means the party chosen with `set_acting_party` is no longer available, and every other tool is refused until the choice is replaced, so do not call them to check. Once the user agrees, call `set_acting_party` with another party they name, or with no party to return to their own books.

One refusal you can clear yourself: on a new connection, a tool that changes data is refused until the acting party is confirmed. If the user was working on another party's books, call `set_acting_party` with that party again; otherwise call `get_acting_party`. Check that the party it returns is the one the user means, then call the refused tool again.
