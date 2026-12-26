const test = require('node:test');
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const { mkdtempSync, rmSync, writeFileSync } = require('node:fs');
const { join } = require('node:path');
const { tmpdir } = require('node:os');

const {
  argValue,
  assertMutationGateAllowed,
  assertProjectBelongsToEnvironment,
  configValue,
  isIntegrationSafeEnvironment,
  isPlaceholder,
  loadEnvFile,
  normalize,
  parseList,
  requiredConfigValue,
  stripQuotes,
} = require('../lib-integration/integration/config.js');

function sorted(set) {
  return Array.from(set).sort();
}

test('mutation gate allows confirmed mutable runs for integration-safe environments', () => {
  assert.doesNotThrow(() => {
    assertMutationGateAllowed({
      confirmed: true,
      mutationsAllowed: true,
      environmentName: 'dev',
      integrationSafeEnvironments: new Set(['dev', 'staging']),
    });
  });
});

test('mutation gate rejects missing confirmation flag', () => {
  assert.throws(
    () => assertMutationGateAllowed({
      confirmed: false,
      mutationsAllowed: true,
      environmentName: 'dev',
      integrationSafeEnvironments: new Set(['dev']),
    }),
    /without --confirm and CATVOX_INTEGRATION_MUTATIONS_ALLOWED=1/
  );
});

test('mutation gate rejects missing mutation opt-in', () => {
  assert.throws(
    () => assertMutationGateAllowed({
      confirmed: true,
      mutationsAllowed: false,
      environmentName: 'dev',
      integrationSafeEnvironments: new Set(['dev']),
    }),
    /without --confirm and CATVOX_INTEGRATION_MUTATIONS_ALLOWED=1/
  );
});

test('mutation gate rejects environments outside the integration-safe allowlist', () => {
  assert.throws(
    () => assertMutationGateAllowed({
      confirmed: true,
      mutationsAllowed: true,
      environmentName: 'prod',
      integrationSafeEnvironments: new Set(['dev']),
    }),
    /CATVOX_ENVIRONMENT=prod/
  );
});

test('mutation gate rejects empty integration-safe allowlists', () => {
  assert.throws(
    () => assertMutationGateAllowed({
      confirmed: true,
      mutationsAllowed: true,
      environmentName: 'dev',
      integrationSafeEnvironments: new Set(),
    }),
    /CATVOX_ENVIRONMENT=dev/
  );
});

test('integration tests refuse a project that is not the one in the environment config', () => {
  const dir = mkdtempSync(join(tmpdir(), 'catvox-project-'));
  const file = join(dir, 'safe.xcconfig');
  const config = (...lines) => writeFileSync(file, lines.join('\n'));
  const tier = 'CATVOX_ENVIRONMENT_PROTECTED = false';
  const refused = (pattern, name = 'safe', project = 'safe-project') =>
    assert.throws(() => assertProjectBelongsToEnvironment(name, project, file), pattern);

  try {
    config('CATVOX_ENVIRONMENT = safe', 'CATVOX_PROJECT_ID = safe-project', tier);
    assert.doesNotThrow(() => assertProjectBelongsToEnvironment('safe', 'safe-project', file));
    refused(/in project protected-project: .*CATVOX_PROJECT_ID is 'protected-project'/, 'safe', 'protected-project');
    refused(/CATVOX_ENVIRONMENT is 'other'/, 'other');

    config('CATVOX_ENVIRONMENT = safe', tier);
    refused(/CATVOX_PROJECT_ID is not set/);
    config('CATVOX_ENVIRONMENT = safe', 'CATVOX_PROJECT_ID = safe-project', 'CATVOX_PROJECT_ID = other', tier);
    refused(/must be assigned exactly once/);
    rmSync(file);
    refused(/does not exist/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('integration tests default to the committed config of the named environment', () => {
  assert.throws(
    () => assertProjectBelongsToEnvironment('no-such-environment', 'any-project'),
    /config\/environments\/no-such-environment\.xcconfig does not exist/
  );
});

test('the integration run stops at a foreign project before any backend call', () => {
  const dir = mkdtempSync(join(tmpdir(), 'catvox-harness-'));
  const config = join(dir, 'safe.xcconfig');
  const noNetwork = join(dir, 'no-network.js');

  try {
    writeFileSync(config, [
      'CATVOX_ENVIRONMENT = safe',
      'CATVOX_PROJECT_ID = safe-project',
      'CATVOX_ENVIRONMENT_PROTECTED = false',
    ].join('\n'));
    writeFileSync(noNetwork, "globalThis.fetch = () => { throw new Error('reached the network'); };");

    const run = (projectId) => spawnSync(
      process.execPath,
      ['--require', noNetwork, join(__dirname, '../lib-integration/integration/verifyQuotaContract.js'), '--confirm'],
      {
        encoding: 'utf8',
        env: {
          PATH: process.env.PATH,
          GOOGLE_APPLICATION_CREDENTIALS: '/nonexistent',
          CATVOX_ENVIRONMENT: 'safe',
          CATVOX_ENV_CONFIG: config,
          CATVOX_PROJECT_ID: projectId,
          CATVOX_INTEGRATION_MUTATIONS_ALLOWED: '1',
          CATVOX_INTEGRATION_SAFE_ENVIRONMENTS: 'safe',
          CATVOX_SIGNED_UPLOAD_URL_ENDPOINT: 'https://upload.invalid',
          CATVOX_ANALYSE_VIDEO_ENDPOINT: 'https://analyse.invalid',
          CATVOX_FIREBASE_APP_ID: 'app',
          CATVOX_FIREBASE_API_KEY: 'key',
          CATVOX_IOS_BUNDLE_ID: 'bundle',
          CATVOX_APP_CHECK_DEBUG_TOKEN: 'token',
        },
      }
    );

    const foreign = run('protected-project');
    assert.equal(foreign.status, 1);
    assert.match(foreign.stderr, /Refusing to touch backend data in project protected-project/);
    assert.doesNotMatch(foreign.stderr, /reached the network|Cleanup/);

    // Control: its own project gets past the gate, to the blocked first call.
    assert.match(run('safe-project').stderr, /reached the network/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('parseList trims entries and drops empty items', () => {
  assert.deepEqual(sorted(parseList('dev')), ['dev']);
  assert.deepEqual(sorted(parseList('dev,staging')), ['dev', 'staging']);
  assert.deepEqual(sorted(parseList(' dev , staging ')), ['dev', 'staging']);
  assert.deepEqual(sorted(parseList('dev,,staging')), ['dev', 'staging']);
  assert.deepEqual(sorted(parseList('')), []);
});

test('integration-safe predicate accepts environments present in the allowlist', () => {
  assert.equal(isIntegrationSafeEnvironment('dev', parseList('dev,staging')), true);
});

test('integration-safe predicate rejects environments outside the allowlist', () => {
  assert.equal(isIntegrationSafeEnvironment('prod', parseList('dev,staging')), false);
});

test('integration-safe predicate trims environment names before matching', () => {
  assert.equal(isIntegrationSafeEnvironment(' dev ', parseList('dev')), true);
});

test('integration-safe predicate rejects empty allowlists', () => {
  assert.equal(isIntegrationSafeEnvironment('dev', parseList('')), false);
});

test('integration-safe predicate accepts comma-separated allowlists with surrounding whitespace', () => {
  assert.equal(isIntegrationSafeEnvironment('staging', parseList(' dev , staging ')), true);
});

test('integration-safe predicate keeps environment matching case-sensitive', () => {
  assert.equal(isIntegrationSafeEnvironment('Dev', parseList('dev')), false);
  assert.equal(isIntegrationSafeEnvironment('dev', parseList('Dev')), false);
});

test('loadEnvFile reads simple values without overwriting existing env', () => {
  const dir = mkdtempSync(join(tmpdir(), 'catvox-env-'));
  const envFile = join(dir, 'integration.env');
  const env = {
    EXISTING: 'from-process',
  };

  try {
    writeFileSync(
      envFile,
      [
        '# comment',
        '',
        'SIMPLE=value',
        'DOUBLE_QUOTED="quoted value"',
        "SINGLE_QUOTED='single quoted'",
        'NO_EQUALS',
        'EXISTING=from-file',
        ' SPACED_KEY = spaced ',
      ].join('\n')
    );

    loadEnvFile(envFile, env);

    assert.equal(env.SIMPLE, 'value');
    assert.equal(env.DOUBLE_QUOTED, 'quoted value');
    assert.equal(env.SINGLE_QUOTED, 'single quoted');
    assert.equal(env.NO_EQUALS, undefined);
    assert.equal(env.EXISTING, 'from-process');
    assert.equal(env.SPACED_KEY, 'spaced');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('loadEnvFile ignores missing path values', () => {
  const env = {};
  loadEnvFile('', env);
  loadEnvFile(undefined, env);
  assert.deepEqual(env, {});
});

test('argValue supports --name=value and --name value forms', () => {
  assert.equal(argValue(['--env-file=dev.env'], '--env-file'), 'dev.env');
  assert.equal(argValue(['--env-file', 'dev.env'], '--env-file'), 'dev.env');
  assert.equal(argValue(['--skip-log'], '--env-file'), undefined);
});

test('config value helpers trim values and support aliases', () => {
  const env = {
    PRIMARY: '  primary ',
    ALIAS: 'alias',
    BLANK: '   ',
  };

  assert.equal(normalize(' value '), 'value');
  assert.equal(normalize('   '), undefined);
  assert.equal(stripQuotes('"quoted"'), 'quoted');
  assert.equal(stripQuotes("'quoted'"), 'quoted');
  assert.equal(configValue(env, 'BLANK', 'ALIAS'), 'alias');
  assert.equal(requiredConfigValue(env, 'PRIMARY'), 'primary');
  assert.throws(
    () => requiredConfigValue(env, 'MISSING', 'ALSO_MISSING'),
    /MISSING or ALSO_MISSING/
  );
});

test('placeholder helper rejects generated config placeholder patterns', () => {
  assert.equal(isPlaceholder('replace-with-dev-firebase-app-id'), true);
  assert.equal(isPlaceholder('$(CATVOX_FIREBASE_APP_ID)'), true);
  assert.equal(isPlaceholder('<firebase-app-id>'), true);
  assert.equal(isPlaceholder('TODO'), true);
  assert.equal(isPlaceholder('1:99523926611:ios:9b3848f13783e1c585c4a6'), false);
  assert.equal(isPlaceholder('AIza-real-looking-key'), false);
});

test('required config value rejects placeholders before downstream network calls', () => {
  assert.throws(
    () => requiredConfigValue({ APP_ID: 'replace-with-dev-firebase-app-id' }, 'APP_ID'),
    /Invalid placeholder integration configuration/
  );
});
