#!/usr/bin/env python3
"""Static lock-order audit of postfiatl1v2 crates/node (PR #593 review, task_593b).

Two locks (PR #593's canonical order is L1 before L2):
  L1  redb transactional writer lease: transactional_store_lease(), .transactional_store(),
      hold_transactional_store()  (an open of the shared writable redb handle)
  L2  .ordered-commit.lock: lock_ordered_commit() (recover_ordered_commit_journal() takes and releases
      it inside; it is audited as its own fn, and a call to it is an ordinary call)

For every fn under crates/node/src (fn span = from its `fn` line to the first line that is
its own indentation + "}"), list each acquisition with file:line and classify:
  L1>L2         L1 taken first (canonical)
  L2>L1         an L1 open appears AFTER L2 in the same fn: lexical inversion
  L2+call>L1    L2 held, then a call to a fn that (transitively, by name) opens L1
  L1 only / L2 only
Test code (#[test] fns, #[cfg(test)] mod blocks, *_tests.rs, tests/) is tagged `test`.
Name-based call graph over free-fn calls (same-name fns merged; method calls are not followed); every
L2>L1 and L2+call>L1 row is a candidate for hand review, not a verdict.
Usage: lockaudit.py <checkout>            human table + SUMMARY
       lockaudit.py <checkout> --tsv      one row per fn
       lockaudit.py <checkout> --why FN.. shortest name-based call chain from FN to an L1 open
"""
import collections
import os
import re
import sys

FN = re.compile(r'^(\s*)(?:pub(?:\([^)]*\))?\s+)?(?:const\s+)?(?:async\s+)?(?:unsafe\s+)?(?:extern\s+"C"\s+)?fn\s+(\w+)')
L1 = re.compile(r'\b(transactional_store_lease|hold_transactional_store)\s*\(|\.transactional_store\s*\(\s*\)')
L2 = re.compile(r'\block_ordered_commit\s*\(')
# free-fn calls only: type-qualified calls (File::open, Arc::new) and method calls (.verify())
# are removed first (TYPEQ/METHOD), so a same-named crates/node fn is not wrongly linked
TYPEQ = re.compile(r'\b[A-Z]\w*(?:::<[^>]*>)?::\w+')
METHOD = re.compile(r'\.\s*\w+\s*(?:::<[^>]*>)?\s*\(')
CALL = re.compile(r'\b([a-z_][a-z0-9_]*)\s*(?:::<[^>]*>)?\s*\(')
# generic names shared by many unrelated fns/trait methods; never followed in the call graph
GENERIC = {'new', 'drop', 'read', 'write', 'stop', 'open', 'execute', 'verify', 'parent', 'worker', 'run',
           'get', 'from', 'into', 'apply', 'insert', 'remove', 'load', 'save', 'check', 'default', 'build',
           'start', 'close', 'flush', 'commit', 'finish', 'call', 'handle', 'process', 'next', 'init'}
DEFS = GENERIC | {'transactional_store_lease', 'transactional_store', 'hold_transactional_store',
        'lock_ordered_commit', 'recover_ordered_commit_journal'}


def calls(text):
    return CALL.findall(METHOD.sub(' ', TYPEQ.sub('', text)))


def strip(line):
    """Drop // comments and string literal contents (keeps line numbers)."""
    line = re.sub(r'"(?:\\.|[^"\\])*"', '""', line)
    i = line.find('//')
    return line if i < 0 else line[:i]


def fns_of(path, rel):
    raw = open(path, encoding='utf-8').read().split('\n')
    lines = [strip(x) for x in raw]
    test_file = '/tests/' in rel or rel.endswith('_tests.rs') or rel.endswith('/tests.rs')
    test_until = -1  # end line of an enclosing #[cfg(test)] mod
    out = []
    i = 0
    while i < len(lines):
        line = lines[i]
        prev = [lines[j].strip() for j in range(max(0, i - 4), i)]
        if re.match(r'^\s*(pub(\([^)]*\))?\s+)?mod\s+\w+\s*\{', line) and '#[cfg(test)]' in prev[-1:]:
            ind = len(line) - len(line.lstrip(' '))
            end = next((k for k in range(i + 1, len(lines)) if lines[k].rstrip() == ' ' * ind + '}'), len(lines) - 1)
            test_until = max(test_until, end)
        m = FN.match(line)
        if m and not line.rstrip().endswith(';'):
            ind = len(m.group(1))
            end = next((k for k in range(i, len(lines)) if lines[k].rstrip() == ' ' * ind + '}'
                        or (k == i and line.rstrip().endswith('}'))), len(lines) - 1)
            is_test = test_file or i <= test_until or any(p.startswith('#[test') or p.startswith('#[tokio::test') for p in prev)
            out.append({'file': rel, 'name': m.group(2), 'start': i + 1, 'end': end + 1,
                        'test': is_test, 'body': [(k + 1, lines[k]) for k in range(i + 1, end + 1)]})
        i += 1
    # a nested fn's lines belong to the innermost fn only
    for f in out:
        inner = [(g['start'], g['end']) for g in out if g is not f and f['start'] < g['start'] <= f['end']]
        f['body'] = [(n, t) for (n, t) in f['body'] if not any(a <= n <= b for a, b in inner)]
    return out


def scan(root):
    base = os.path.join(root, 'crates/node/src')
    allf = []
    for d, _, files in os.walk(base):
        for f in sorted(files):
            if f.endswith('.rs'):
                p = os.path.join(d, f)
                allf += fns_of(p, os.path.relpath(p, root))
    for f in allf:
        f['l1'] = [n for n, t in f['body'] if L1.search(t)]
        f['l2'] = [n for n, t in f['body'] if L2.search(t)]
        f['calls'] = [(n, c) for n, t in f['body'] for c in calls(t) if c not in DEFS]
    # transitive "opens L1" by fn name (production fns only)
    opens = {f['name'] for f in allf if f['l1'] and not f['test']}
    by_name = {}
    for f in allf:
        if not f['test']:
            by_name.setdefault(f['name'], []).append(f)
    changed = True
    while changed:
        changed = False
        for name, fs in by_name.items():
            if name not in opens and any(c in opens for f in fs for _, c in f['calls']):
                opens.add(name)
                changed = True
    rows = []
    for f in allf:
        if not (f['l1'] or f['l2']):
            continue
        seq = sorted([(n, 'L1') for n in f['l1']] + [(n, 'L2') for n in f['l2']])
        first2 = f['l2'][0] if f['l2'] else None
        if f['l1'] and f['l2']:
            order = 'L1>L2' if f['l1'][0] < first2 else 'L2>L1'
            if order == 'L1>L2' and any(n > first2 for n in f['l1']):
                order = 'L1>L2>L1'
        elif f['l2']:
            later = sorted({(n, c) for n, c in f['calls'] if n > first2 and c in opens})
            order = 'L2+call>L1' if later else 'L2 only'
            if later:
                seq += [(n, 'call:' + c) for n, c in later]
        else:
            order = 'L1 only'
        rows.append(('test' if f['test'] else 'prod', f['file'], f['start'], f['name'], order,
                     ' '.join(f'{t}@{n}' for n, t in sorted(seq))))
    return sorted(rows, key=lambda r: (r[0], r[1], r[2]))


def load(root):
    allf = []
    base = os.path.join(root, 'crates/node/src')
    for d, _, files in os.walk(base):
        for f in sorted(files):
            if f.endswith('.rs'):
                p = os.path.join(d, f)
                allf += fns_of(p, os.path.relpath(p, root))
    return allf


def why(allf, start):
    by_name = {}
    for f in allf:
        if not f['test']:
            by_name.setdefault(f['name'], []).append(f)
    prev = {start: None}
    q = collections.deque([start])
    while q:
        name = q.popleft()
        for f in by_name.get(name, []):
            hit = next((n for n, t in f['body'] if L1.search(t)), None)
            if hit:
                chain, cur = [f"{name} ({f['file']}:{hit} opens L1)"], name
                while prev[cur]:
                    cur, at = prev[cur]
                    chain.append(f'{cur} ({at})')
                print('WHY ' + ' <- '.join(chain))
                return
            for n, t in f['body']:
                for c in calls(t):
                    if c in by_name and c not in prev and c not in GENERIC:
                        prev[c] = (name, f"{f['file']}:{n}")
                        q.append(c)
    print(f'WHY {start}: no L1 open reachable')


def main():
    root = sys.argv[1]
    if '--why' in sys.argv:
        allf = load(root)
        for name in sys.argv[sys.argv.index('--why') + 1:]:
            why(allf, name)
        return
    rows = scan(root)
    if '--tsv' in sys.argv:
        for r in rows:
            print('\t'.join(map(str, r)))
        return
    for r in rows:
        print(f'{r[0]:4} {r[1]}:{r[2]} fn {r[3]}  {r[4]}  [{r[5]}]')
    for kind in ('prod', 'test'):
        rs = [r for r in rows if r[0] == kind]
        c = lambda k: sum(1 for r in rs if r[4] == k)
        print(f'SUMMARY {kind} fns={len(rs)} L1>L2={c("L1>L2")} L1>L2>L1={c("L1>L2>L1")} L2>L1={c("L2>L1")} '
              f'L2+call>L1={c("L2+call>L1")} L1_only={c("L1 only")} L2_only={c("L2 only")}')


main()
