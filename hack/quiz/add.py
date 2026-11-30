"""Insert new questions into a bank, each at the end of its domain's section."""
import re, sys, yaml

def scalar(text):
    text = text.strip()
    risky = (': ' in text or ' #' in text or text[0] in '\'"`!&*?|>%@-[]{},#' or text.endswith(':')
             or text.lower() in ('yes', 'no', 'true', 'false', 'null', '~') or re.fullmatch(r'[-+]?[0-9.]+', text))
    if risky:
        return '"' + text.replace('\\', '\\\\').replace('"', '\\"') + '"'
    return text

def render(q):
    assert len(q['options']) == 4 and 1 <= q['answer'] <= 4, q['id']
    out = [f"  - id: {q['id']}", f"    domain: {q['domain']}", f"    question: {scalar(q['question'])}", "    options:"]
    out += [f"      - {scalar(o)}" for o in q['options']]
    out += [f"    answer: {q['answer']}", f"    explanation: {scalar(q['explanation'])}", f"    reference: {q['reference']}"]
    return '\n'.join(out) + '\n'

def balance(questions, start=0):
    """Put the right option of the n-th question in position n mod 4. The quiz
    shuffles the options when it asks, so the order in the file is only
    bookkeeping; this keeps the bank from leaning on one position."""
    for n, q in enumerate(questions):
        want = (start + n) % 4
        have = q['answer'] - 1
        opts = list(q['options'])
        opts[want], opts[have] = opts[have], opts[want]
        q['options'], q['answer'] = opts, want + 1

def insert(path, sections, questions):
    """sections: domain slug -> the section comment that FOLLOWS it (None for the last)."""
    text = open(path).read()
    have = set(re.findall(r'^  - id: (\S+)$', text, flags=re.M))
    balance([q for q in questions if q['id'] not in have])
    for domain, following in sections.items():
        block = ''.join(render(q) for q in questions if q['domain'] == domain and q['id'] not in have)
        if not block:
            continue
        if following is None:
            text = text.rstrip('\n') + '\n' + block
        else:
            i = text.index(following)
            text = text[:i] + block + text[i:]
    open(path, 'w').write(text)
    data = yaml.safe_load(open(path))
    ids = [q['id'] for q in data['questions']]
    assert len(ids) == len(set(ids)), 'duplicate ids'
    per = {}
    pos = {}
    for q in data['questions']:
        per[q['domain']] = per.get(q['domain'], 0) + 1
        pos[q['answer']] = pos.get(q['answer'], 0) + 1
    print(path, len(ids), 'questions', per, 'answer positions', dict(sorted(pos.items())))
