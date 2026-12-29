#!/usr/bin/env python3
"""Content checks of SKILL.md for tests/run.sh (third spec, 2026-12-06, "Workflow-only plugin skill", S3-AC-15 to
S3-AC-21). Standard library only; Python 3.8+.

  skill_checks.py front    SKILL DESCRIPTION           S3-AC-15
  skill_checks.py headings SKILL                       S3-AC-16
  skill_checks.py tokens   SKILL LISTED REQUIRED       S3-AC-17 (LISTED and REQUIRED: names, one per line)
  skill_checks.py reconcile SKILL                      S3-AC-18
  skill_checks.py duplicates SKILL                     S3-AC-19
  skill_checks.py budget   SKILL                       S3-AC-20
  skill_checks.py unchanged SKILL BASE_SKILL           S3-AC-21

Prints one line per failed expectation (the runner turns each into a failure) and exits 0; exits 2 on a usage
error. A section is its "## " heading line through the line before the next "## " heading (or the end of the
file), trailing blank lines dropped.
"""
import re
import sys

HEADINGS = [
    "Ground rules",
    "Month-end review",
    "Budget check",
    "Build a budget",
    "Debt payoff",
    "Compare scenarios",
    "Reconcile an account",
    "Clean up duplicates",
    "When a call is refused",
]
UNCHANGED = ["Ground rules", "Month-end review", "Debt payoff", "Compare scenarios", "When a call is refused"]
# The paragraph big-books #728 added to "When a call is refused".
UNCONFIRMED_PARTY = (
    "One refusal you can clear yourself: on a new connection, a tool that changes data is refused until "
    "the acting party is confirmed. If the user was working on another party's books, call "
    "`set_acting_party` with that party again; otherwise call `get_acting_party`. Check that the party it"
    " returns is the one the user means, then call the refused tool again."
)
TOOL_TOKEN = re.compile(r"^[a-z][a-z0-9_]*$")
LIST_ITEM = re.compile(r"^\s*(\d+[.)]|[-*+])\s")
SENTENCE_BREAK = re.compile(r"[.!?][)\"'`]*\s+\S")

# What find_duplicate_journals returns for a group (big-books DuplicateJournalGroup).
DUPLICATE_GROUP_FIELDS = {"name", "amount", "unitType", "kind", "journalIds", "journalDates"}

problems = []


def problem(message):
    problems.append(message)


def read(path):
    with open(path, encoding="utf-8", newline="") as f:
        return f.read()


def sections(text):
    """[(heading, section text)] in file order."""
    found = []
    for line in text.split("\n"):
        if line.startswith("## "):
            found.append((line[3:].rstrip(), [line]))
        elif found:
            found[-1][1].append(line)
    result = []
    for heading, lines in found:
        while lines and not lines[-1].strip():
            lines.pop()
        result.append((heading, "\n".join(lines) + "\n"))
    return result


def section(text, heading):
    matches = [body for name, body in sections(text) if name == heading]
    if not matches:
        problem("SKILL.md has no '## %s' section" % heading)
        return None
    return matches[0]


def backticked(text):
    """Every backticked span, pairing backticks left to right on each line."""
    return re.findall(r"`([^`\n]*)`", text)


def list_items(text):
    """Each list item: its first line (a numbered or bulleted line) plus the non-blank lines that continue it."""
    items = []
    current = None
    for line in text.split("\n"):
        if LIST_ITEM.match(line):
            current = [line]
            items.append(current)
        elif not line.strip() or line.startswith("#"):
            current = None
        elif current is not None:
            current.append(line)
    return ["\n".join(item) for item in items]


def scalar(value):
    """A one-line YAML scalar's value: plain, single-quoted or double-quoted."""
    if len(value) >= 2 and value[0] == value[-1] == '"':
        return re.sub(r'\\(["\\])', r"\1", value[1:-1])
    if len(value) >= 2 and value[0] == value[-1] == "'":
        return value[1:-1].replace("''", "'")
    if value[:1] in (">", "|"):
        return None
    return value


# ---- the checks ------------------------------------------------------------------------------------------


def check_front(skill, description):
    text = read(skill)
    lines = text.splitlines()
    if not lines or lines[0] != "---":
        problem("SKILL.md does not start with a '---' front matter line")
        return
    try:
        end = lines.index("---", 1)
    except ValueError:
        problem("SKILL.md's front matter has no closing '---'")
        return
    front = lines[1:end]
    names = [l for l in front if re.match(r"^name:", l)]
    if len(names) != 1 or scalar(names[0][len("name:"):].strip()) != "bigbooks":
        problem("front matter name is not bigbooks: %s" % names)
    descriptions = [l for l in front if re.match(r"^description:", l)]
    if len(descriptions) != 1:
        problem("front matter has %d description lines, expected one" % len(descriptions))
    else:
        got = scalar(descriptions[0][len("description:"):].strip())
        if got is None:
            problem("front matter description is a block scalar; expected the text on one line")
        elif got != description:
            problem("front matter description differs from B1's (%d characters, expected %d): %r"
                    % (len(got), len(description), got[:400]))
    if len(lines) > 300:
        problem("SKILL.md has %d lines, at most 300" % len(lines))


def check_headings(skill):
    text = read(skill)
    got = [line[3:].rstrip() for line in text.split("\n") if line.startswith("## ")]
    if got != HEADINGS:
        problem("## headings are %s, expected %s" % (" | ".join(got), " | ".join(HEADINGS)))
    if re.search(r"^#+\s+What you can do\s*$", text, re.M):
        problem("SKILL.md has a heading 'What you can do'")


def check_tokens(skill, listed_file, required_file):
    text = read(skill)
    listed = set(read(listed_file).split())
    required = read(required_file).split()
    tokens = sorted(set(t for t in backticked(text) if TOOL_TOKEN.match(t)))
    extra = [t for t in tokens if t not in listed]
    if extra:
        problem("backticked tool-name tokens outside the 28 names of B2: %s" % " ".join(extra))
    missing = [t for t in required if t not in tokens]
    if missing:
        problem("SKILL.md does not name (backticked): %s" % " ".join(missing))


def check_reconcile(skill):
    body = section(read(skill), "Reconcile an account")
    if body is None:
        return
    if "likelyMatches" not in body:
        problem("Reconcile an account: no likelyMatches")
    first_inv = body.find("reconcile_investment_account")
    if first_inv < 0:
        problem("Reconcile an account: reconcile_investment_account does not appear")
        return
    bank_links = [m.start() for m in re.finditer("link_bank_transaction", body)]
    if not bank_links:
        problem("Reconcile an account: link_bank_transaction does not appear")
    if not [i for i in bank_links if i < first_inv]:
        problem("Reconcile an account: link_bank_transaction does not appear before the first reconcile_investment_account")
    if "link_bank_transaction" not in body[first_inv:]:
        problem("Reconcile an account: link_bank_transaction does not appear after the first reconcile_investment_account")
    after = body[first_inv:]
    for word in ("missingOnBooks", "extraOnBooks"):
        if word not in after:
            problem("Reconcile an account: no %s after the first reconcile_investment_account" % word)
    if not re.search(r"\bIt returns no `likelyMatches`\.", after):
        problem("Reconcile an account: no 'It returns no `likelyMatches`.' after the first "
                "reconcile_investment_account")
    if not re.search(r"\b[Nn]ever `reconcile_bank_account`", body):
        problem("Reconcile an account: no 'never `reconcile_bank_account`'")


def check_double_booked(body):
    """find_duplicate_journals says a DOUBLE_BOOKED group is "probably" one transaction recorded more than once, so the
    step must say so, and give the checks and the user's confirmation before it names merge_journals. The checks may
    use only fields that tool returns, and the old claim, stated as fact, may not come back anywhere in the section."""
    if re.search(r"records\s+one\s+transaction\s+twice", body, re.I):
        problem("Clean up duplicates: states as fact that a group 'records one transaction twice'")
    items = [item for item in list_items(body) if "DOUBLE_BOOKED" in item]
    if not items:
        problem("Clean up duplicates: DOUBLE_BOOKED is in no list item")
        return
    before, merge, _ = items[0].partition("`merge_journals`")
    if not merge:
        problem("Clean up duplicates: the list item with DOUBLE_BOOKED does not name `merge_journals`")
    if not re.search(r"`DOUBLE_BOOKED` group is probably\b", before):
        problem("Clean up duplicates: no '`DOUBLE_BOOKED` group is probably' before `merge_journals`: %r" % items[0])
    for what, pattern in (
        ("a check of `journalDates`", r"\bcheck\b[^.]*`journalDates`"),
        ("showing the user the name, amount and dates", r"\bshow the user\b[^.]*\bname, amount and dates\b"),
        ("regular repeats such as rent as separate transactions to keep",
         r"\brepeats\b[^.]*\brent\b[^.]*\bseparate transactions\b[^.]*\bkeep\b"),
        ("equal purchases a few days apart as possibly separate",
         r"\bequal purchases a few days apart can be separate\b"),
        ("the user's confirmation", r"\buser confirms\b"),
    ):
        if not re.search(pattern, before):
            problem("Clean up duplicates: the list item with DOUBLE_BOOKED lacks %s before `merge_journals`" % what)
    for field in backticked(items[0]):
        if re.match(r"^[a-z]+[A-Z]\w*$", field) and field not in DUPLICATE_GROUP_FIELDS:
            problem("Clean up duplicates: the list item with DOUBLE_BOOKED names `%s`, which find_duplicate_journals "
                    "does not return" % field)
    for item in items[1:]:
        if "`merge_journals`" in item and "probably" not in item:
            problem("Clean up duplicates: a later list item merges a DOUBLE_BOOKED group without 'probably': %r" % item)


def check_group_sizes(body):
    """find_duplicate_journals returns groups of two or more journals, whatever the kind. The BANK_REPORTED step must hold
    for any size and keep every transaction, and the TRANSFER_HALVES step may not call every group one transfer's two
    sides. The old claims about exactly two may not stay anywhere in the section."""
    for claim, pattern in (
        ("two real transactions", r"\btwo\s+real\s+transactions\b"),
        ("Keep both", r"\bkeep\s+both\b"),
        ("group is the two sides of one transfer", r"\bgroup\s+is\s+the\s+two\s+sides\s+of\s+one\s+transfer\b"),
    ):
        if re.search(pattern, body, re.I):
            problem("Clean up duplicates: says '%s', but a group can hold more than two" % claim)
    for kind, expected in (
        ("BANK_REPORTED", (
            ("'two or more'", r"\btwo or more\b"),
        )),
        ("TRANSFER_HALVES", (
            ("'typically the two sides of one transfer'", r"\btypically the two sides of one transfer\b"),
            ("'never archive one half'", r"\bnever archive one half\b"),
            ("folding the two with `merge_journals`", r"\bfold the two into one with `merge_journals`"),
            ("not merging a group of more than two whole", r"\bmore than two\b[^.]*\bdo not merge it whole\b"),
            ("pairing a larger group's accounts with `check_transfer_pairs`, naming both, before step 5",
             r"\bdo not merge it whole\b.*\beach two of its accounts\b[^.]*`check_transfer_pairs`[^.]*\bnaming both\b"
             r"[^.]*\bstep 5\b"),
        )),
    ):
        items = [item for item in list_items(body) if "`%s`" % kind in item]
        if not items:
            problem("Clean up duplicates: `%s` is in no list item" % kind)
            continue
        for what, pattern in expected:
            if not re.search(pattern, items[0], re.I):
                problem("Clean up duplicates: the list item with %s lacks %s: %r" % (kind, what, items[0]))
        for item in items:
            if kind == "BANK_REPORTED" and re.search(r"\bboth\b|\btwo\b(?!\s+or\s+more\b)", item, re.I):
                problem("Clean up duplicates: a list item with BANK_REPORTED counts exactly two: %r" % item)
    # every line that names the kind, in a list item or not
    for line in body.split("\n"):
        for phrase in ("keep them all", "never merge or archive one"):
            if "BANK_REPORTED" in line and phrase not in line.lower():
                problem("Clean up duplicates: the line with BANK_REPORTED lacks '%s': %r" % (phrase, line))


def check_duplicates(skill):
    body = section(read(skill), "Clean up duplicates")
    if body is None:
        return
    for kind in ("DOUBLE_BOOKED", "BANK_REPORTED", "TRANSFER_HALVES", "DIFFERENT_ACCOUNTS"):
        if kind not in body:
            problem("Clean up duplicates: %s does not appear" % kind)
    for line in body.split("\n"):
        if "DIFFERENT_ACCOUNTS" in line and "never archive one" not in line:
            problem("Clean up duplicates: the line with DIFFERENT_ACCOUNTS lacks 'never archive one': %r" % line)
    check_double_booked(body)
    check_group_sizes(body)
    check = body.find("check_transfer_pairs")
    repair = body.find("repair_transfer_pairs")
    if check < 0 or repair < 0:
        problem("Clean up duplicates: check_transfer_pairs at %d, repair_transfer_pairs at %d (both must appear)"
                % (check, repair))
    elif repair < check:
        problem("Clean up duplicates: repair_transfer_pairs appears before check_transfer_pairs")
    items = [item for item in list_items(body) if "repair_transfer_pairs" in item]
    if not items:
        problem("Clean up duplicates: repair_transfer_pairs is in no list item")
    elif "confirmation" not in items[0]:
        problem("Clean up duplicates: the list item with repair_transfer_pairs lacks 'confirmation': %r" % items[0])


def check_budget(skill):
    body = section(read(skill), "Build a budget")
    if body is None:
        return
    autofill = body.find("autofill_budgets")
    save = body.find("save_category_budget")
    if autofill < 0 or save < 0:
        problem("Build a budget: autofill_budgets at %d, save_category_budget at %d (both must appear)"
                % (autofill, save))
    elif save < autofill:
        problem("Build a budget: save_category_budget appears before autofill_budgets")
    for phrase in ("replaces nothing", "search_accounts"):
        if phrase not in body:
            problem("Build a budget: no '%s'" % phrase)


def one_added_sentence(old, new):
    """True when NEW is OLD with one inserted sentence that names Build a budget."""
    extra = len(new) - len(old)
    if extra <= 0:
        return False
    for i in range(len(old) + 1):
        if new.startswith(old[:i]) and new.endswith(old[i:]):
            inserted = new[i:i + extra].strip()
            if ("Build a budget" in inserted and re.search(r"[.!?][)\"'`]*$", inserted)
                    and not SENTENCE_BREAK.search(inserted)):
                return True
    return False


def check_unchanged(skill, base_skill):
    text = read(skill)
    base = read(base_skill)
    for heading in UNCHANGED + ["Budget check"]:
        old = [body for name, body in sections(base) if name == heading]
        if not old:
            problem("setup: the base SKILL.md has no '## %s' section" % heading)
            continue
        new = section(text, heading)
        # big-books #816 merged get_liability_statistics into get_statistics.
        renamed = old[0].replace("`get_liability_statistics`", "`get_statistics` with `accountType` LIABILITY")
        if new is None or new == old[0] or new == renamed:
            continue
        if heading == "Budget check" and one_added_sentence(old[0], new):
            continue
        if heading == "When a call is refused" and new == old[0] + "\n" + UNCONFIRMED_PARTY + "\n":
            continue
        problem("'## %s' differs from the base commit's%s" % (
            heading, " beyond one added sentence naming Build a budget" if heading == "Budget check" else ""))


def main(argv):
    checks = {
        "front": (2, check_front),
        "headings": (1, check_headings),
        "tokens": (3, check_tokens),
        "reconcile": (1, check_reconcile),
        "duplicates": (1, check_duplicates),
        "budget": (1, check_budget),
        "unchanged": (2, check_unchanged),
    }
    if len(argv) < 2 or argv[1] not in checks or len(argv) - 2 != checks[argv[1]][0]:
        sys.stderr.write(__doc__)
        return 2
    try:
        checks[argv[1]][1](*argv[2:])
    except OSError as e:
        problem("setup: %s" % e)
    for message in problems:
        print(message)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
