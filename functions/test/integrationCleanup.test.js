const test = require('node:test');
const assert = require('node:assert/strict');

const { runWithCleanup } = require('../lib-integration/integration/cleanup.js');

// In-memory stand-in for the suite's three temporary documents.
function harness({ rejectDeleteOf, rejectTerminate = false } = {}) {
  const state = {
    remaining: new Set(['usage/quota', 'usage/race', 'usage/analysis']),
    attempted: [],
    terminated: 0,
    logs: [],
    errors: [],
  };

  return {
    state,
    config: {
      docs: [...state.remaining].map((label) => ({
        label,
        delete: async () => {
          state.attempted.push(label);
          if (label === rejectDeleteOf) {
            throw new Error('PERMISSION_DENIED');
          }
          state.remaining.delete(label);
        },
      })),
      terminate: async () => {
        state.terminated += 1;
        if (rejectTerminate) {
          throw new Error('terminate failed');
        }
      },
      log: (message) => state.logs.push(message),
      logError: (message, error) => state.errors.push(`${message} ${error.message}`),
    },
  };
}

const ALL_DOCS = ['usage/quota', 'usage/race', 'usage/analysis'];

test('runWithCleanup deletes every document and returns the result of the checks', async () => {
  const { state, config } = harness();

  assert.equal(await runWithCleanup(async () => 'passed', config), 'passed');

  assert.deepEqual(state.attempted, ALL_DOCS);
  assert.equal(state.remaining.size, 0);
  assert.equal(state.terminated, 1);
  assert.deepEqual(state.logs, ['Temporary Firestore docs deleted']);
  assert.deepEqual(state.errors, []);
});

// Each position, so a failure cannot hide the deletes that come after it.
for (const label of ALL_DOCS) {
  test(`runWithCleanup fails a passing run when ${label} cannot be deleted`, async () => {
    const { state, config } = harness({ rejectDeleteOf: label });

    await assert.rejects(
      runWithCleanup(async () => 'passed', config),
      new RegExp(`Integration cleanup failed: could not delete ${label}$`)
    );

    assert.deepEqual(state.attempted, ALL_DOCS);
    assert.deepEqual([...state.remaining], [label]);
    assert.equal(state.terminated, 1);
    assert.deepEqual(state.logs, [], 'must not claim that the documents were deleted');
    assert.deepEqual(state.errors, [`Cleanup: could not delete ${label}: PERMISSION_DENIED`]);
  });
}

test('runWithCleanup keeps the error of the checks when cleanup fails too', async () => {
  const { state, config } = harness({ rejectDeleteOf: 'usage/analysis', rejectTerminate: true });
  const scanError = new Error('analyseVideo returned HTTP 500');

  await assert.rejects(
    runWithCleanup(async () => { throw scanError; }, config),
    (error) => error === scanError
  );

  assert.deepEqual(state.attempted, ALL_DOCS);
  assert.equal(state.terminated, 1);
  assert.equal(state.errors.length, 2, 'both cleanup failures are still logged');
});

test('runWithCleanup cleans up after failed checks', async () => {
  const { state, config } = harness();

  await assert.rejects(
    runWithCleanup(async () => { throw new Error('scan failed'); }, config),
    /^Error: scan failed$/
  );

  assert.equal(state.remaining.size, 0);
  assert.equal(state.terminated, 1);
});

test('runWithCleanup fails a passing run when the client cannot be closed', async () => {
  const { config } = harness({ rejectTerminate: true });

  await assert.rejects(
    runWithCleanup(async () => 'passed', config),
    /Integration cleanup failed: could not close the Firestore client/
  );
});
