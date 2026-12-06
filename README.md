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

- Month-end review: where the month is landing, what is pending, what looks unusual, what is due.
- Budget check: how you are doing against your budget, and the transactions behind it.
- Debt payoff: compare payoff options.
- Scenarios: compare financial scenarios and see the cash forecast.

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
