# BigBooks

Your books, budgets and plans, in conversation. BigBooks keeps your accounts, transactions, budgets and financial plans in one
place; this plugin lets you ask about them from Claude Code, Claude and ChatGPT, and keep your books up to date.

You need a BigBooks account. You sign in once when you add the plugin.

## Install

In Claude Code:

```
claude plugin marketplace add BigBooksApp/bigbooks-plugin
claude plugin install bigbooks@bigbooks
```

Then run `/mcp` in a session, choose BigBooks and sign in.

## What it does

Ask about your books in plain language, and keep them up to date, without leaving the conversation.

- Accounts and balances: find any account, see its balance on any date and its history, add or edit accounts, and set a
  balance to match your bank.
- Transactions: search by merchant, date, amount or tag; record, edit, split, merge, tag, recategorize or archive them;
  rename merchants in bulk.
- Bank and brokerage reconciliation: see your bank's balance beside your books', find what the books are missing or have
  twice, and link bank transactions to the entries that record them. Check which connections need attention.
- Cleanup: find duplicates, unusual amounts, pending transactions, and card payments or transfers recorded in two halves.
- Investments: holdings and their value, and buys, sells, dividends and fees.
- Reports: income statement, balance sheet, net worth over time, cash flow by category, and spending and income trends
  by category, merchant or account.
- Subscriptions and bills: your recurring charges, price increases, lapsed or duplicate subscriptions, and a calendar of
  what is due.
- Budgets: how you are doing against your budget by category, and setting or filling in budgets.
- Month-end review: where the month is landing, what is pending, what looks unusual, what is due.
- Cash forecast: your balances over the coming days, with what-ifs and the transactions you know are coming.
- Debt payoff: compare minimum, avalanche and snowball payoff plans, and see any loan's payment schedule.
- Scenarios: save, copy, run and compare long-range plans, with the people and assumptions they depend on, and see how
  they hold up across many possible markets.
- Documents and notes: read files you attached in BigBooks, save a report you ask for, and have BigBooks remember facts
  you tell it to.

BigBooks records and plans. It never moves money.

## Links

- Support: https://github.com/BigBooksApp/bigbooks-plugin/issues
- Privacy policy: https://www.bigbooks.app/privacy
- Terms of service: https://www.bigbooks.app/terms
- Website: https://www.bigbooks.app

## For maintainers

The plugin itself is the `plugins/bigbooks` folder: only the manifest, `.mcp.json`, the skill, the icon, a README and the
license. `plugins/bigbooks/README.md` is this file up to the "For maintainers" heading, and `scripts/build.sh` fails when
the two drift apart; edit them together. Everything in the listing is generated and checked from `listing/listing.json`.

```
tests/run.sh                                   offline tests (bash, jq, zip, python3)
scripts/build.sh [--allow-missing-demo]        validate, then build dist/bigbooks-openai-<version>.zip
scripts/check-server.sh <mcp-url>              contract check against a live server
scripts/check-listing.sh [--listing <path>]    check that the listing's public URLs answer 200
scripts/local-marketplace.sh <mcp-url> <dir>   a marketplace with the plugin pointed at another server
scripts/release.sh <version> [--push]          bump the version, commit, tag
```

`listing/tools-referenced.txt` lists the tools the skill and the test cases name. The same file is kept in the BigBooks
server repository, where a test proves each name is still published; change both together.

License: MIT.
