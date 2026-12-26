#!/usr/bin/env node
// Keeps the AI instructions small and in one place (ADR-0033):
//   - CLAUDE.md and AGENTS.md are symlinks to AI_INSTRUCTIONS.md
//   - AI_INSTRUCTIONS.md stays under 32 KiB, Codex's default limit. Codex drops
//     everything beyond it without a warning.
//   - AI_INSTRUCTIONS.md and docs/ai-instructions/*.md together stay under 128 KiB
//   - the four roles are defined
//   - every topic file is linked from AI_INSTRUCTIONS.md, and every relative link
//     and heading anchor in these files works
//   - these files use only the Markdown forms that the small reader below knows,
//     so nothing passes because the reader misread it
//   - .codex/AGENTS.md exists, because tools/ai-loop stops without it
//
// Usage: node scripts/check-ai-instructions.mjs [repository root]
import { existsSync, lstatSync, readFileSync, readdirSync, readlinkSync, statSync } from 'node:fs';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

export const CORE_FILE = 'AI_INSTRUCTIONS.md';
export const TOPIC_DIR = 'docs/ai-instructions';
export const SYMLINKS = ['CLAUDE.md', 'AGENTS.md'];
export const AI_LOOP_FILE = '.codex/AGENTS.md';
export const ROLES = ['Architect', 'Project Manager', 'Implementer', 'Reviewer'];
export const CORE_LIMIT_BYTES = 32 * 1024;
export const TOTAL_LIMIT_BYTES = 128 * 1024;

const HOW_TO_SHRINK = 'Merge, shorten or delete rules; do not raise the limit.';

// Stands in for a code span, which a link may have in its label but not in its target.
const CODE = '\u0001';

// A complete inline link: `[label](target)` or `[label](target "title")`. Not an image.
const LINK = /(?<!!)\[[^[\]\\`<]+\]\(([^\s()<>[\]\\`\u0001]+)(?: "[^"\\`<\u0001]*")?\)/g;

// Why a line outside a fenced block can't be read, or null. Each of these can
// hide a link or a heading, or make plain text look like one.
function unreadable(line, text) {
  if (/^[\s>*+\-\d.)]*?(?: {4}|\t)/.test(line)) return 'is indented like a code block. Use a fenced block or less indentation';
  if (/`{3}|~{3}/.test(text)) return 'has a fenced block that does not start at the left margin. Move it there';
  if (/<[!?/a-z]/i.test(text)) return 'has HTML or an HTML comment. Use plain Markdown';
  if (/[\\`]/.test(text)) return 'has a backslash or an unclosed ` outside code. Put it in a code span';
  if (/[[\]]/.test(text)) return 'has a bracket that is not part of a complete link. Write [text](target), or use a code span';
  return null;
}

// Reads the few Markdown forms that these files may use: headings, fenced
// blocks, code spans on one line, task boxes and complete inline links. Any
// other line that could be misread is reported in `problems`, not guessed at.
export function readMarkdown(markdown) {
  const headings = [];
  const targets = [];
  const problems = [];
  let fence = null;
  markdown.split(/\r\n?|\n/).forEach((line, index) => {
    if (fence) {
      const end = line.match(/^ {0,3}(`{3,}|~{3,})[ \t]*$/)?.[1];
      if (end && end[0] === fence[0] && end.length >= fence.length) fence = null;
      return;
    }
    fence = line.match(/^(`{3,}(?!.*`)|~{3,})/)?.[1] ?? null;
    if (fence || line.trim() === '') return;

    const heading = line.match(/^#{1,6}[ \t]+(\S.*?)(?:[ \t]+#+)?[ \t]*$/)?.[1];
    if (heading) headings.push(heading);

    const text = line
      .replace(/(`+)(?!`)(?:.*?[^`])\1(?!`)|`+|\\/g, (match, run) => (run ? CODE : match))
      .replace(LINK, (_, target) => {
        targets.push(target);
        return 'link';
      })
      .replace(/^(\s*(?:[-*+]|\d+\.) )\[[ xX]\] /, '$1');
    const reason = unreadable(line, text);
    if (reason) problems.push(`line ${index + 1} ${reason}.`);
  });
  return { headings, targets, problems };
}

// The anchors GitHub gives to headings, with -1, -2… for repeated ones.
export function anchors(markdown) {
  const seen = new Map();
  return new Set(
    readMarkdown(markdown).headings.map((heading) => {
      const slug = heading
        .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
        .toLowerCase()
        .replace(/[^\p{L}\p{N}\s_-]/gu, '')
        .replace(/\s/g, '-');
      const count = seen.get(slug) ?? 0;
      seen.set(slug, count + 1);
      return count === 0 ? slug : `${slug}-${count}`;
    })
  );
}

// Returns a list of problems; an empty list means everything is fine.
export function checkAiInstructions(root) {
  const problems = [];
  const corePath = join(root, CORE_FILE);

  if (!existsSync(corePath)) return [`${CORE_FILE} is missing.`];
  if (!lstatSync(corePath).isFile()) return [`${CORE_FILE} must be a regular file.`];

  for (const name of SYMLINKS) {
    const stat = lstatSync(join(root, name), { throwIfNoEntry: false });
    if (!stat?.isSymbolicLink()) {
      problems.push(`${name} must be a symlink to ${CORE_FILE}. Restore it with: ln -sf ${CORE_FILE} ${name}`);
    } else if (readlinkSync(join(root, name)) !== CORE_FILE) {
      problems.push(`${name} points to ${readlinkSync(join(root, name))}, not to ${CORE_FILE}.`);
    }
  }

  if (!statSync(join(root, AI_LOOP_FILE), { throwIfNoEntry: false })?.isFile()) {
    problems.push(`${AI_LOOP_FILE} is missing. tools/ai-loop stops without it, so keep the pointer file.`);
  }

  const topicDir = join(root, TOPIC_DIR);
  const topicFiles = existsSync(topicDir)
    ? readdirSync(topicDir, { recursive: true })
        .map(String)
        .filter((name) => name.endsWith('.md'))
        .sort()
        .map((name) => join(topicDir, name))
    : [];
  if (topicFiles.length === 0) problems.push(`${TOPIC_DIR} has no topic files.`);

  const bytes = (path) => readFileSync(path).length;
  const coreBytes = bytes(corePath);
  if (coreBytes >= CORE_LIMIT_BYTES) {
    problems.push(`${CORE_FILE} is ${coreBytes} bytes; it must stay under ${CORE_LIMIT_BYTES}. ${HOW_TO_SHRINK}`);
  }
  const totalBytes = topicFiles.reduce((sum, path) => sum + bytes(path), coreBytes);
  if (totalBytes >= TOTAL_LIMIT_BYTES) {
    problems.push(
      `${CORE_FILE} and ${TOPIC_DIR} are ${totalBytes} bytes together; they must stay under ${TOTAL_LIMIT_BYTES}. ${HOW_TO_SHRINK}`
    );
  }

  const core = readFileSync(corePath, 'utf8');
  const coreHeadings = readMarkdown(core).headings;
  for (const role of ROLES) {
    if (!coreHeadings.includes(role)) problems.push(`${CORE_FILE} has no "${role}" heading.`);
  }

  const linkedFromCore = new Set();
  for (const path of [corePath, ...topicFiles]) {
    const name = relative(root, path);
    const { targets, problems: unread } = readMarkdown(readFileSync(path, 'utf8'));
    problems.push(...unread.map((problem) => `${name} ${problem}`));
    for (const link of targets) {
      if (/^[a-z][a-z0-9+.-]*:/i.test(link)) continue;
      const hash = link.indexOf('#');
      const file = hash < 0 ? link : link.slice(0, hash);
      const anchor = hash < 0 ? '' : link.slice(hash + 1);
      const target = file ? resolve(dirname(path), decodeURIComponent(file)) : path;
      if (path === corePath) linkedFromCore.add(target);
      if (!existsSync(target)) {
        problems.push(`${name} links to ${link}, which does not exist.`);
      } else if (anchor && target.endsWith('.md') && !anchors(readFileSync(target, 'utf8')).has(anchor)) {
        problems.push(`${name} links to ${link}, but that heading does not exist.`);
      }
    }
  }
  for (const path of topicFiles) {
    if (!linkedFromCore.has(path)) {
      problems.push(`${relative(root, path)} is not linked from ${CORE_FILE}, so no agent will find it.`);
    }
  }

  return problems;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const root = resolve(process.argv[2] ?? join(dirname(fileURLToPath(import.meta.url)), '..'));
  const problems = checkAiInstructions(root);
  if (problems.length > 0) {
    for (const problem of problems) console.error(`error: ${problem}`);
    process.exit(1);
  }
  console.log('AI instructions: links, roles and size limits are fine.');
}
