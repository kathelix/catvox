#!/usr/bin/env node
// Keeps the AI instructions small and in one place (ADR-0033):
//   - CLAUDE.md and AGENTS.md are symlinks to AI_INSTRUCTIONS.md
//   - AI_INSTRUCTIONS.md stays under 32 KiB, Codex's default limit. Codex drops
//     everything beyond it without a warning.
//   - AI_INSTRUCTIONS.md and docs/ai-instructions/*.md together stay under 128 KiB
//   - the four roles are defined
//   - every topic file is linked from AI_INSTRUCTIONS.md, and every relative link
//     and heading anchor in these files works
//   - these files contain no HTML comment and no link form that this small reader
//     can't check, so nothing can pass by being hidden from it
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

// Blanks fenced blocks, so that a `#` comment in one is not read as a heading.
function withoutFences(markdown) {
  let fence = null;
  return markdown
    .split('\n')
    .map((line) => {
      const marker = line.match(/^\s*(`{3,}|~{3,})/)?.[1];
      if (fence) {
        if (marker && marker[0] === fence[0] && marker.length >= fence.length) fence = null;
        return '';
      }
      if (marker) {
        fence = marker;
        return '';
      }
      return line;
    })
    .join('\n');
}

function headings(markdown) {
  return [...withoutFences(markdown).matchAll(/^#{1,6}\s+(.+?)\s*#*\s*$/gm)].map((m) => m[1]);
}

// The anchors GitHub gives to headings, with -1, -2… for repeated ones.
export function anchors(markdown) {
  const seen = new Map();
  return new Set(
    headings(markdown).map((heading) => {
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

function withoutCode(markdown) {
  return withoutFences(markdown).replace(/(`+)(?!`)[^\n]*?(?<!`)\1(?!`)/g, '');
}

// An inline link's `](target)` or `](target "title")`.
const INLINE_LINK = /\]\(\s*(?:<([^<>\n]+)>|([^\s()<>]+))(?:\s+(?:"[^"\n]*"|'[^'\n]*'))?\s*\)/y;

// Reads the inline links, and names every form it can't read instead of
// skipping it. (markdownlint already refuses raw HTML such as `<a href>`.)
function readLinks(markdown) {
  const text = withoutCode(markdown);
  const targets = [];
  const unsupported = [];
  if (text.includes('<!--')) {
    unsupported.push('has an HTML comment, which hides text from readers but not from every agent. Remove it.');
  }
  for (const [, label] of text.matchAll(/^\s*\[([^\]\n]+)\]:/gm)) {
    unsupported.push(`defines the reference link [${label}]. Write the link inline: [text](target).`);
  }
  for (const { index } of text.matchAll(/\]\(/g)) {
    INLINE_LINK.lastIndex = index;
    const match = INLINE_LINK.exec(text);
    if (match) targets.push(match[1] ?? match[2]);
    else unsupported.push(`has a link that this check can't read: ${text.slice(index, index + 60).split('\n')[0]}`);
  }
  return { targets, unsupported };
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
  const coreHeadings = headings(core);
  for (const role of ROLES) {
    if (!coreHeadings.includes(role)) problems.push(`${CORE_FILE} has no "${role}" heading.`);
  }

  const linkedFromCore = new Set();
  for (const path of [corePath, ...topicFiles]) {
    const name = relative(root, path);
    const { targets, unsupported } = readLinks(readFileSync(path, 'utf8'));
    for (const reason of unsupported) problems.push(`${name} ${reason}`);
    for (const link of targets) {
      if (/^[a-z][a-z0-9+.-]*:/i.test(link)) continue;
      const [file, anchor] = link.split('#');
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
