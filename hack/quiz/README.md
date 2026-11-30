# Adding questions to a bank

`add.py` inserts questions into `quizzes/<exam>.yaml`, each at the end of
its domain's section, quotes what YAML would misread, skips ids the bank
already has, and puts the right option of the n-th new question in position
n mod 4, so that a bank does not lean on one position (the quiz shuffles
the options when it asks; the order in the file is bookkeeping).

A batch is a short Python file that builds a list of questions and calls
`insert(path, sections, questions)`; `sections` maps a domain's slug to the
section comment that follows it in the file (`None` for the last domain).
The function prints the counts per domain and per answer position, which
are the numbers `docs/exam-coverage.md` and the README's `sev exam` table
have to follow.

What the tool cannot do is the part that matters: every explanation is
written from the page it cites and read against it a second time, and every
question has exactly one option that can be defended.
