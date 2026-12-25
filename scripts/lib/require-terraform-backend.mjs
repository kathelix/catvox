#!/usr/bin/env node
// Refuse (exit 2) unless the Terraform root in the current directory is
// initialized against the state this run is for.
//
// Every Terraform command that reads or changes state uses the backend its last
// `init` recorded, whatever variables it is given now. That can be another
// environment's: from an earlier `init` on the same machine (`make smoke` runs
// one too), or because `init -backend=false` leaves the old backend in place.
// So this reads what Terraform itself will read, not what the caller configured.
// Run it right before each such command: every one reads the record again, and an
// `init` elsewhere can change it in between, even during a plan.
//
// Each environment has its own state bucket, and each root its own prefix in it.
// Both must match. Two roots usually have separate records, but one absolute
// TF_DATA_DIR gives them the same one.
//
// Usage: cd <terraform root> && node require-terraform-backend.mjs <state-bucket> <state-prefix> <init command>

import { readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';

const [bucket, prefix, initCommand] = process.argv.slice(2);
if (!bucket || !prefix || !initCommand) {
  refuse('usage: require-terraform-backend.mjs <state-bucket> <state-prefix> <init command>');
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

const actual = (backend?.type === 'gcs' && backend.config) || {};
if (actual.bucket !== bucket || actual.prefix !== prefix) {
  refuse(
    `Terraform is initialized against state bucket '${actual.bucket ?? 'none'}', prefix '${actual.prefix ?? 'none'}' ` +
    `(${resolve(file)}), but this run is for bucket '${bucket}', prefix '${prefix}'. ` +
    `Run '${initCommand}', without -backend=false in the init flags or TF_CLI_ARGS_init, then re-run.`
  );
}

function refuse(message) {
  console.error(`error: ${message}`);
  process.exit(2);
}
