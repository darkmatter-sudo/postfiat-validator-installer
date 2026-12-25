"""Write wallet-proxy/review_pr890_harness.js next to the tree's test_message_protocol.js (review only).

The upstream file runs its test functions in main() and stops at the first failure. The harness is a copy of the
file whose last statement (main().catch(...)) is replaced by a loop that runs main()'s preamble checks and each
test function main() calls, in the same order, and prints "JSTEST ok|FAIL <name>" for each, so that every killing
test is named. Exit 1 if any failed.
Usage: python3 -I jsharness.py <tree>
"""
import re
import sys
from pathlib import Path

tree = Path(sys.argv[1])
src = (tree / "wallet-proxy" / "test_message_protocol.js").read_text(encoding="utf-8")
tail = "main().catch((err) => {\n  console.error(err);\n  process.exit(1);\n});\n"
if src.count(tail) != 1 or not src.endswith(tail):
    sys.exit("unexpected end of test_message_protocol.js")
body = src[src.index("async function main() {"):src.rindex(tail)]
names = re.findall(r"^\s+(?:await )?(test\w+)\(\);$", body, re.M)
preamble = body[len("async function main() {"):body.index(names[0]) - len("  await ") if f"await {names[0]}" in body
                else body.index(names[0])].rsplit("\n", 1)[0]
driver = ["(async () => {", "  let failed = 0;",
          "  const run = async (name, fn) => {",
          "    try { await fn(); console.log(`JSTEST ok ${name}`); }",
          "    catch (e) { failed++; console.log(`JSTEST FAIL ${name}: ${String(e && e.message).split('\\n')[0].slice(0, 200)}`); }",
          "  };",
          f"  await run('main-preamble', async () => {{{preamble}\n  }});"]
driver += [f"  await run('{n}', {n});" for n in names]
driver += ["  console.log(`JSTEST_SUMMARY total=" + str(len(names) + 1) + " failed=${failed}`);",
           "  process.exit(failed ? 1 : 0);", "})();", ""]
(tree / "wallet-proxy" / "review_pr890_harness.js").write_text(src[: -len(tail)] + "\n".join(driver), encoding="utf-8")
print(f"HARNESS {len(names) + 1} entries: main-preamble {' '.join(names)}")
