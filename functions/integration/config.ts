import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

type Environment = Record<string, string | undefined>;

export type MutationGate = {
  confirmed: boolean;
  mutationsAllowed: boolean;
  environmentName: string;
  integrationSafeEnvironments: Set<string>;
};

// This module runs from functions/integration and, compiled, from
// functions/lib-integration/integration.
function repositoryScript(name: string): string {
  const path = [
    join(__dirname, '../../../scripts/lib', name),
    join(__dirname, '../../scripts/lib', name),
  ].find((candidate) => existsSync(candidate));

  if (!path) {
    throw new Error(`Unable to locate scripts/lib/${name}`);
  }

  return path;
}

const placeholderHelpers = require(repositoryScript('config-placeholders.cjs')) as {
  isPlaceholder(value: string): boolean;
};

export const { isPlaceholder } = placeholderHelpers;

export function configValue(env: Environment, ...keys: string[]): string | undefined {
  for (const key of keys) {
    const value = normalize(env[key]);
    if (value) {
      return value;
    }
  }

  return undefined;
}

export function requiredConfigValue(
  env: Environment,
  primaryKey: string,
  ...aliasKeys: string[]
): string {
  const value = configValue(env, primaryKey, ...aliasKeys);
  if (!value) {
    throw new Error(
      `Missing required integration configuration: ${[primaryKey, ...aliasKeys].join(' or ')}`
    );
  }

  if (isPlaceholder(value)) {
    throw new Error(
      `Invalid placeholder integration configuration for ${[primaryKey, ...aliasKeys].join(' or ')}`
    );
  }

  return value;
}

export function argValue(argv: string[], name: string): string | undefined {
  const prefix = `${name}=`;
  for (let index = 0; index < argv.length; index += 1) {
    const value = argv[index];
    if (value.startsWith(prefix)) {
      return value.slice(prefix.length);
    }
    if (value === name) {
      return argv[index + 1];
    }
  }

  return undefined;
}

export function loadEnvFile(path: string | undefined, env: Environment = process.env): void {
  const normalizedPath = normalize(path);
  if (!normalizedPath) {
    return;
  }

  for (const line of readFileSync(normalizedPath, 'utf8').split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith('#')) {
      continue;
    }

    const separator = trimmed.indexOf('=');
    if (separator === -1) {
      continue;
    }

    const key = trimmed.slice(0, separator).trim();
    const value = stripQuotes(trimmed.slice(separator + 1).trim());
    if (key && env[key] === undefined) {
      env[key] = value;
    }
  }
}

export function parseList(value: string): Set<string> {
  return new Set(
    value
      .split(',')
      .map((item) => item.trim())
      .filter((item) => item.length > 0)
  );
}

export function isIntegrationSafeEnvironment(
  environmentName: string,
  integrationSafeEnvironments: Set<string>
): boolean {
  const normalizedEnvironmentName = normalize(environmentName);
  if (!normalizedEnvironmentName) {
    return false;
  }

  return integrationSafeEnvironments.has(normalizedEnvironmentName);
}

export function normalize(value: string | undefined): string | undefined {
  if (value === undefined) {
    return undefined;
  }

  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

export function stripQuotes(value: string): string {
  if (
    (value.startsWith('"') && value.endsWith('"')) ||
    (value.startsWith("'") && value.endsWith("'"))
  ) {
    return value.slice(1, -1);
  }

  return value;
}

export function assertMutationGateAllowed(gate: MutationGate): void {
  if (!gate.confirmed || !gate.mutationsAllowed) {
    throw new Error(
      'Refusing to touch backend data without --confirm and CATVOX_INTEGRATION_MUTATIONS_ALLOWED=1'
    );
  }

  if (!isIntegrationSafeEnvironment(gate.environmentName, gate.integrationSafeEnvironments)) {
    throw new Error(
      `Refusing to touch backend data for CATVOX_ENVIRONMENT=${gate.environmentName}. ` +
      'Add it to CATVOX_INTEGRATION_SAFE_ENVIRONMENTS only for environments that are safe for mutable tests.'
    );
  }
}

// The mutation gate goes by environment name, while the project ID can come from
// the shell. A safe environment's name proves nothing about another project, so
// refuse one that is not in that environment's xcconfig.
export function assertProjectBelongsToEnvironment(
  environmentName: string,
  projectId: string,
  environmentConfig = `config/environments/${environmentName}.xcconfig`
): void {
  const reader = spawnSync(
    'bash',
    [repositoryScript('read-environment-tier.sh'), environmentConfig, environmentName, projectId],
    { encoding: 'utf8' }
  );

  if (reader.status !== 0) {
    throw new Error(
      `Refusing to touch backend data in project ${projectId}: ` +
      (reader.stderr?.trim() || reader.error?.message || `the check exited ${reader.status}`)
    );
  }
}
