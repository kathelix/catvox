#!/usr/bin/env node
// Refuse (exit 2) unless the Terraform root in the current directory is
// initialized against the state bucket this run is for.
//
// Terraform plans, applies, imports, and destroys against the backend its last
// `init` recorded, whatever variables it is given now. That can be another
// environment's: from an earlier `init` on the same machine (`make smoke` runs
// one too), or because `init -backend=false` leaves the old backend in place.
// So this reads what Terraform itself will read, not what the caller configured,
// and runs right before Terraform acts.
//
// Each environment has its own state bucket, so the bucket identifies it. The
// prefix only tells the two roots apart, and each root has its own directory.
//
// Usage: cd <terraform root> && node require-terraform-backend.mjs <state-bucket> <init command>

import { readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';

const [expected, initCommand] = process.argv.slice(2);
if (!expected || !initCommand) {
  refuse('usage: require-terraform-backend.mjs <state-bucket> <init command>');
}

// Terraform keeps this file in TF_DATA_DIR when that is set and not empty.
const file = join(process.env.TF_DATA_DIR || '.terraform', 'terraform.tfstate');

let backend;
try {
  backend = JSON.parse(readFileSync(file, 'utf8')).backend;
} catch (error) {
  refuse(
    error.code === 'ENOENT'
      ? `Terraform is not initialized here (no ${resolve(file)}). Run '${initCommand}' first.`
      : `cannot read the initialized Terraform backend from ${resolve(file)}: ${error.message}`
  );
}

const actual = backend?.type === 'gcs' ? backend.config?.bucket : undefined;
if (actual !== expected) {
  refuse(
    `Terraform is initialized against state bucket '${actual ?? 'none'}' (${resolve(file)}), but this run is for ` +
    `'${expected}'. Run '${initCommand}', without -backend=false in the init flags, then re-run.`
  );
}

function refuse(message) {
  console.error(`error: ${message}`);
  process.exit(2);
}
