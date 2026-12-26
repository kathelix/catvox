// Tests for scripts/check-ai-instructions.mjs. Each one breaks a good copy in one
// way and expects exactly that complaint. The Markdown workflow runs them; run
// them locally with `node --test scripts/test/check-ai-instructions.test.mjs`.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  CORE_LIMIT_BYTES,
  TOTAL_LIMIT_BYTES,
  anchors,
  checkAiInstructions,
} from '../check-ai-instructions.mjs';

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const script = join(repoRoot, 'scripts', 'check-ai-instructions.mjs');

const CORE = [
  '# Instructions',
  '## Roles',
  '### Architect',
  '### Project Manager',
  '### Implementer',
  '### Reviewer',
  'See [iOS](docs/ai-instructions/ios.md#build-and-test) and [roles](#roles).',
  '',
].join('\n');
const TOPIC = '# iOS\n\n## Build and test\n\nBack to [the core](../../AI_INSTRUCTIONS.md).\n';

function fixture(t, change = () => {}) {
  const root = mkdtempSync(join(tmpdir(), 'ai-instructions-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, 'docs', 'ai-instructions'), { recursive: true });
  mkdirSync(join(root, '.codex'));
  const files = {
    core: join(root, 'AI_INSTRUCTIONS.md'),
    topic: join(root, 'docs', 'ai-instructions', 'ios.md'),
    claude: join(root, 'CLAUDE.md'),
    agents: join(root, 'AGENTS.md'),
    codex: join(root, '.codex', 'AGENTS.md'),
  };
  writeFileSync(files.core, CORE);
  writeFileSync(files.topic, TOPIC);
  writeFileSync(files.codex, '# Codex\n');
  symlinkSync('AI_INSTRUCTIONS.md', files.claude);
  symlinkSync('AI_INSTRUCTIONS.md', files.agents);
  change(files, root);
  return root;
}

function assertOnlyProblem(root, pattern) {
  const problems = checkAiInstructions(root);
  assert.equal(problems.length, 1, `expected one problem, got: ${JSON.stringify(problems)}`);
  assert.match(problems[0], pattern);
}

const padTo = (text, size) => text + 'x'.repeat(size - Buffer.byteLength(text));

test('this repository passes', () => {
  assert.deepEqual(checkAiInstructions(repoRoot), []);
});

test('a good copy passes', (t) => {
  assert.deepEqual(checkAiInstructions(fixture(t)), []);
});

test('the core file must stay under its limit', (t) => {
  const under = fixture(t, ({ core }) => writeFileSync(core, padTo(CORE, CORE_LIMIT_BYTES - 1)));
  assert.deepEqual(checkAiInstructions(under), []);
  const at = fixture(t, ({ core }) => writeFileSync(core, padTo(CORE, CORE_LIMIT_BYTES)));
  assertOnlyProblem(at, /AI_INSTRUCTIONS\.md is 32768 bytes; it must stay under 32768/);
});

test('sizes count bytes, not characters', (t) => {
  const root = fixture(t, ({ core }) => writeFileSync(core, CORE + 'é'.repeat(CORE_LIMIT_BYTES / 2)));
  assertOnlyProblem(root, /must stay under 32768/);
});

test('all the files together must stay under their limit', (t) => {
  const room = TOTAL_LIMIT_BYTES - Buffer.byteLength(CORE);
  const under = fixture(t, ({ topic }) => writeFileSync(topic, padTo(TOPIC, room - 1)));
  assert.deepEqual(checkAiInstructions(under), []);
  const at = fixture(t, ({ topic }) => writeFileSync(topic, padTo(TOPIC, room)));
  assertOnlyProblem(at, /are 131072 bytes together; they must stay under 131072/);
});

for (const name of ['claude', 'agents']) {
  test(`${name}: a copy, a missing file and a wrong target are refused`, (t) => {
    const copy = fixture(t, (files) => {
      rmSync(files[name]);
      writeFileSync(files[name], CORE);
    });
    assertOnlyProblem(copy, /must be a symlink to AI_INSTRUCTIONS\.md/);
    const missing = fixture(t, (files) => rmSync(files[name]));
    assertOnlyProblem(missing, /must be a symlink to AI_INSTRUCTIONS\.md/);
    const wrong = fixture(t, (files) => {
      rmSync(files[name]);
      symlinkSync('README.md', files[name]);
    });
    assertOnlyProblem(wrong, /points to README\.md, not to AI_INSTRUCTIONS\.md/);
  });
}

test('the core file must exist and be a regular file', (t) => {
  assertOnlyProblem(fixture(t, ({ core }) => rmSync(core)), /AI_INSTRUCTIONS\.md is missing/);
  const linked = fixture(t, ({ core }, root) => {
    rmSync(core);
    writeFileSync(join(root, 'other.md'), CORE);
    symlinkSync('other.md', core);
  });
  assertOnlyProblem(linked, /must be a regular file/);
});

test('every role needs its own heading outside code blocks', (t) => {
  const missing = fixture(t, ({ core }) => writeFileSync(core, CORE.replace('### Reviewer\n', '')));
  assertOnlyProblem(missing, /no "Reviewer" heading/);
  const fenced = CORE.replace('### Reviewer\n', '```text\n### Reviewer\n```\n');
  assertOnlyProblem(fixture(t, ({ core }) => writeFileSync(core, fenced)), /no "Reviewer" heading/);
});

test('broken links and anchors are refused, in the core and in topic files', (t) => {
  const noFile = fixture(t, ({ core }) => writeFileSync(core, `${CORE}[x](docs/none.md)\n`));
  assertOnlyProblem(noFile, /links to docs\/none\.md, which does not exist/);
  const noAnchor = fixture(t, ({ core }) => writeFileSync(core, `${CORE}[x](#none)\n`));
  assertOnlyProblem(noAnchor, /links to #none, but that heading does not exist/);
  const topic = fixture(t, (files) => writeFileSync(files.topic, `${TOPIC}[x](none.md)\n`));
  assertOnlyProblem(topic, /ios\.md links to none\.md, which does not exist/);
});

test('links with code in their text are checked; code and web links are not', (t) => {
  const code = fixture(t, ({ core }) => writeFileSync(core, `${CORE}[\`x\`](none.md)\n`));
  assertOnlyProblem(code, /links to none\.md/);
  const ignored = '[web](https://example.com/none.md)\n\n```text\n[x](none.md)\n```\n';
  assert.deepEqual(
    checkAiInstructions(fixture(t, ({ core }) => writeFileSync(core, CORE + ignored))),
    []
  );
});

test('a titled link is checked like any other', (t) => {
  const bad = fixture(t, ({ core }) => writeFileSync(core, `${CORE}[x](docs/none.md "More")\n`));
  assertOnlyProblem(bad, /links to docs\/none\.md, which does not exist/);
  const good = '[`x`](docs/ai-instructions/ios.md#build-and-test "More")\n';
  assert.deepEqual(checkAiInstructions(fixture(t, ({ core }) => writeFileSync(core, CORE + good))), []);
});

test('everything after the first # is the anchor', (t) => {
  const link = '[x](docs/ai-instructions/ios.md#build-and-test#none)\n';
  const root = fixture(t, ({ core }) => writeFileSync(core, CORE + link));
  assertOnlyProblem(root, /#build-and-test#none, but that heading does not exist/);
});

test('text that only looks like a link does not count as one', (t) => {
  const link = '[iOS](docs/ai-instructions/ios.md#build-and-test)';
  const lookalikes = [
    link.slice(1),
    `\\${link}`,
    '[iOS\\](docs/ai-instructions/ios.md#build-and-test)',
    `!${link}`,
    `\`${link}\``,
    `<!-- ${link} -->`,
    `    ${link}`,
  ];
  for (const text of lookalikes) {
    const core = CORE.replace(/^See .*$/m, `\n${text}`);
    const problems = checkAiInstructions(fixture(t, (files) => writeFileSync(files.core, core)));
    const hidden = problems.some((p) => /AI_INSTRUCTIONS\.md line \d+ (is|has) /.test(p));
    const unlinked = problems.some((p) => /ios\.md is not linked/.test(p));
    assert.ok(hidden || unlinked, `accepted: ${text}`);
  }
});

test('Markdown that the check cannot read is refused, in the core and in topic files', (t) => {
  const lines = {
    '[x][ref]': /a bracket that is not part of a complete link/,
    '[ref]: none.md': /a bracket/,
    '> [ref]: none.md': /a bracket/,
    '- [`ref`]: none.md': /a bracket/,
    '[x](none(1).md)': /a bracket/,
    '[x]()': /a bracket/,
    '<!-- hidden': /an HTML comment/,
    '<a href="none.md">x</a>': /has HTML/,
    '\\[x](none.md)': /a backslash/,
    'an open ` here': /an unclosed `/,
    '\t[x](#roles)': /indented like a code block/,
    '>     [x](#roles)': /indented like a code block/,
    '1.     [x](#roles)': /indented like a code block/,
    '> ~~~ [x](#roles)': /a fenced block that does not start at the left margin/,
    '- item\n  ```\n\n[x](none.md)': /a fenced block that does not start at the left margin/,
    '[x](`none.md`)': /a bracket/,
  };
  for (const [line, reason] of Object.entries(lines)) {
    for (const name of ['core', 'topic']) {
      const base = name === 'core' ? CORE : TOPIC;
      const root = fixture(t, (files) => writeFileSync(files[name], `${base}\n${line}\n`));
      const problems = checkAiInstructions(root);
      assert.ok(problems.some((p) => /\.md line \d+ /.test(p) && reason.test(p)), `${name} accepted: ${line}`);
    }
  }
});

test('HTML comments cannot hide a role', (t) => {
  const role = CORE.replace('### Reviewer\n', '<!--\n### Reviewer\n-->\n');
  assertOnlyProblem(fixture(t, ({ core }) => writeFileSync(core, role)), /line 6 has HTML or an HTML comment/);
});

test('code, task boxes and fenced blocks may contain anything', (t) => {
  const text = [
    '- [ ] open',
    '- [x] done',
    'Use `<!-- x -->`, `[ref]: none.md`, `\\` or ``a ` [b``.',
    '```html',
    '<!-- x --> [x](none.md) \\',
    '```js',
    '[ref]: none.md',
    '```',
    '',
  ].join('\n');
  assert.deepEqual(checkAiInstructions(fixture(t, ({ core }) => writeFileSync(core, CORE + text))), []);
});

test('the pointer file that ai-loop needs must stay', (t) => {
  assertOnlyProblem(fixture(t, ({ codex }) => rmSync(codex)), /\.codex\/AGENTS\.md is missing/);
});

test('a topic file that the core does not link is refused', (t) => {
  const root = fixture(t, (_, dir) =>
    writeFileSync(join(dir, 'docs', 'ai-instructions', 'lost.md'), '# Lost\n')
  );
  assertOnlyProblem(root, /lost\.md is not linked from AI_INSTRUCTIONS\.md/);
});

test('anchors match the ones GitHub makes', () => {
  const found = anchors('# What runs when\n## Teardown and "not found"\n## CI\n## CI\n## `x` and [y](z)\n');
  assert.deepEqual(
    [...found],
    ['what-runs-when', 'teardown-and-not-found', 'ci', 'ci-1', 'x-and-y']
  );
});

test('the command exits 1 and names the problem', (t) => {
  const good = spawnSync(process.execPath, [script, fixture(t)], { encoding: 'utf8' });
  assert.equal(good.status, 0, good.stderr);
  const root = fixture(t, ({ claude }) => rmSync(claude));
  const bad = spawnSync(process.execPath, [script, root], { encoding: 'utf8' });
  assert.equal(bad.status, 1);
  assert.match(bad.stderr, /^error: CLAUDE\.md must be a symlink/);
});
