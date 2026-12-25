const test = require('node:test');
const assert = require('node:assert/strict');
const { mkdtempSync, rmSync } = require('node:fs');
const { join } = require('node:path');
const { tmpdir } = require('node:os');

const {
  ANALYSIS_FIXTURE_CONTENT_TYPE,
  KNOWN_PERSONAS,
  analysisFixturePath,
  analysisPayloadIssues,
  isRetryableAnalysisStatus,
  readAnalysisFixture,
  verifyRealAnalysisPath,
} = require('../lib-integration/integration/analysisPath.js');

const SIGNED_URL_ENDPOINT = 'https://signed.example.test';
const ANALYSE_ENDPOINT = 'https://analyse.example.test';
const UPLOAD_URL = 'https://storage.example.test/upload?X-Goog-Signature=abc';
const GCS_URI = 'gs://catvox-raw-videos-unit/analysis-path.mov';
const UUID_V4 = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

const VALID_PAYLOAD = {
  primary_emotion: 'Curious',
  confidence_score: 0.82,
  analysis: 'The cat watches the toy with forward ears. Its tail is relaxed.',
  persona_type: 'The Secret Agent',
  cat_thought: 'I have the target in sight.',
  owner_tip: 'Offer short play sessions with a wand toy.',
};

function jsonResponse(status, body) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8' },
  });
}

// Replaces global fetch for one test. `analyseResponses` are returned in
// order for the analyseVideo POSTs; every request is recorded.
function mockBackend(t, { analyseResponses, uploadStatus = 200, signedStatus = 200 }) {
  const calls = [];
  const original = global.fetch;
  let analyseIndex = 0;
  global.fetch = async (url, init = {}) => {
    const headers = new Headers(init.headers);
    calls.push({ url: String(url), method: init.method, headers, body: init.body });
    if (url === SIGNED_URL_ENDPOINT) {
      return signedStatus === 200
        ? jsonResponse(200, { signedUrl: UPLOAD_URL, gcsUri: GCS_URI })
        : jsonResponse(signedStatus, { error: 'nope' });
    }
    if (url === UPLOAD_URL) {
      return new Response(uploadStatus === 200 ? '' : '<Error>Denied</Error>', { status: uploadStatus });
    }
    if (url === ANALYSE_ENDPOINT) {
      const next = analyseResponses[analyseIndex];
      analyseIndex += 1;
      if (!next) throw new Error('unexpected extra analyseVideo call');
      return typeof next === 'function' ? next() : next;
    }
    throw new Error(`unexpected fetch ${url}`);
  };
  t.after(() => {
    global.fetch = original;
  });
  return calls;
}

function baseConfig(overrides = {}) {
  const warnings = [];
  const sleeps = [];
  const config = {
    signedUrlEndpoint: SIGNED_URL_ENDPOINT,
    analyseEndpoint: ANALYSE_ENDPOINT,
    appCheckToken: 'app-check-token',
    userId: 'analysis-path-test-1',
    fixture: Buffer.from('fixture-bytes'),
    retryDelayMs: 1234,
    log: () => {},
    warn: (message) => warnings.push(message),
    sleep: async (ms) => {
      sleeps.push(ms);
    },
    ...overrides,
  };
  return { config, warnings, sleeps };
}

function analyseCalls(calls) {
  return calls.filter((call) => call.url === ANALYSE_ENDPOINT);
}

test('isRetryableAnalysisStatus retries only Vertex quota and server errors', () => {
  for (const status of [429, 500, 502, 503, 504, 599]) {
    assert.equal(isRetryableAnalysisStatus(status), true, `status ${status}`);
  }
  for (const status of [200, 400, 401, 403, 404, 409, 413, 428, 430, 499, 600]) {
    assert.equal(isRetryableAnalysisStatus(status), false, `status ${status}`);
  }
});

test('analysisPayloadIssues accepts a complete payload', () => {
  assert.deepEqual(analysisPayloadIssues(VALID_PAYLOAD), []);
  assert.deepEqual(analysisPayloadIssues({ ...VALID_PAYLOAD, confidence_score: 0 }), []);
  assert.deepEqual(analysisPayloadIssues({ ...VALID_PAYLOAD, confidence_score: 1 }), []);
});

test('analysisPayloadIssues reports each missing, blank or mistyped field', () => {
  assert.deepEqual(analysisPayloadIssues(null), ['payload_not_object']);
  assert.deepEqual(analysisPayloadIssues([]), ['payload_not_object']);
  assert.deepEqual(analysisPayloadIssues('text'), ['payload_not_object']);

  const { cat_thought: _omitted, ...missing } = VALID_PAYLOAD;
  assert.deepEqual(analysisPayloadIssues(missing), ['invalid_cat_thought']);
  assert.deepEqual(analysisPayloadIssues({ ...VALID_PAYLOAD, owner_tip: '   ' }), ['invalid_owner_tip']);
  assert.deepEqual(analysisPayloadIssues({ ...VALID_PAYLOAD, persona_type: 7 }), ['invalid_persona_type']);

  for (const score of [-0.01, 1.01, Number.NaN, Number.POSITIVE_INFINITY, '0.5', null]) {
    assert.deepEqual(
      analysisPayloadIssues({ ...VALID_PAYLOAD, confidence_score: score }),
      ['invalid_confidence_score'],
      `score ${String(score)}`
    );
  }
});

test('known personas match the six app persona labels', () => {
  assert.deepEqual([...KNOWN_PERSONAS].sort(), [
    'The Affectionate Sweetheart',
    'The Chaotic Hunter',
    'The Dramatic Diva',
    'The Existential Philosopher',
    'The Grumpy Boss',
    'The Secret Agent',
  ]);
});

test('the committed analysis fixture is found from the compiled harness and is a small QuickTime clip', () => {
  const path = analysisFixturePath();
  assert.match(path, /integration[/\\]fixtures[/\\]analysis-path\.mov$/);
  const bytes = readAnalysisFixture();
  assert.ok(bytes.length > 1000 && bytes.length < 200 * 1024, `fixture is ${bytes.length} bytes`);
  // ISO base media file: the 'ftyp' box type sits at byte offset 4.
  assert.equal(bytes.subarray(4, 8).toString('latin1'), 'ftyp');
  assert.equal(ANALYSIS_FIXTURE_CONTENT_TYPE, 'video/quicktime');
});

// The repository is public, and phone clips carry GPS coordinates, the capture
// time and the phone model. See functions/integration/fixtures/README.md.
const PHONE_METADATA = /com\.apple\.quicktime\.|\u00a9(?:xyz|mak|mod|day|swr)|ISO6709|iPhone/;

test('the committed analysis fixture carries no location or device metadata', () => {
  assert.doesNotMatch(readAnalysisFixture().toString('latin1'), PHONE_METADATA);
});

test('the metadata guard recognises the keys a phone clip carries', () => {
  for (const key of ['com.apple.quicktime.location.ISO6709', '\u00a9xyz', 'com.apple.quicktime.model', 'iPhone 15']) {
    assert.match(Buffer.from(`moov${key}`, 'latin1').toString('latin1'), PHONE_METADATA);
  }
});

test('analysisFixturePath fails loudly when the fixture is missing', () => {
  const dir = mkdtempSync(join(tmpdir(), 'catvox-fixture-'));
  try {
    assert.throws(() => analysisFixturePath(dir), /Unable to locate integration fixture analysis-path\.mov/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('verifyRealAnalysisPath runs the app scan path once when analysis succeeds', async (t) => {
  const calls = mockBackend(t, { analyseResponses: [jsonResponse(200, VALID_PAYLOAD)] });
  const { config, warnings, sleeps } = baseConfig();

  const result = await verifyRealAnalysisPath(config);

  assert.equal(result.attempts, 1);
  assert.equal(result.gcsUri, GCS_URI);
  assert.equal(result.personaType, 'The Secret Agent');
  assert.equal(result.confidenceScore, 0.82);
  assert.deepEqual(warnings, []);
  assert.deepEqual(sleeps, []);
  assert.deepEqual(calls.map((call) => call.url), [SIGNED_URL_ENDPOINT, UPLOAD_URL, ANALYSE_ENDPOINT]);

  const [signed, upload, analyse] = calls;
  assert.equal(signed.headers.get('X-Firebase-AppCheck'), 'app-check-token');
  assert.deepEqual(JSON.parse(signed.body), {
    filename: 'analysis-path.mov',
    contentType: 'video/quicktime',
    userId: 'analysis-path-test-1',
  });

  assert.equal(upload.method, 'PUT');
  assert.equal(upload.headers.get('Content-Type'), 'video/quicktime');
  assert.equal(upload.headers.get('X-Firebase-AppCheck'), null, 'the app never sends App Check to GCS');
  assert.equal(Buffer.from(upload.body).toString(), 'fixture-bytes');

  assert.equal(analyse.headers.get('X-Firebase-AppCheck'), 'app-check-token');
  const analyseBody = JSON.parse(analyse.body);
  assert.equal(analyseBody.gcsUri, GCS_URI);
  assert.equal(analyseBody.userId, 'analysis-path-test-1');
  assert.match(analyseBody.analysisRequestId, UUID_V4);
});

test('verifyRealAnalysisPath retries once on a 5xx with a fresh request ID', async (t) => {
  const calls = mockBackend(t, {
    analyseResponses: [jsonResponse(503, { error: 'busy' }), jsonResponse(200, VALID_PAYLOAD)],
  });
  const { config, warnings, sleeps } = baseConfig();

  const result = await verifyRealAnalysisPath(config);

  assert.equal(result.attempts, 2);
  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /HTTP 503 .*retrying once in 1 s/);
  assert.deepEqual(sleeps, [1234]);
  const ids = analyseCalls(calls).map((call) => JSON.parse(call.body).analysisRequestId);
  assert.equal(ids.length, 2);
  assert.notEqual(ids[0], ids[1]);
  // The clip is uploaded once and reused by the retry.
  assert.equal(calls.filter((call) => call.url === UPLOAD_URL).length, 1);
});

test('verifyRealAnalysisPath retries a 429 once and then fails', async (t) => {
  const calls = mockBackend(t, {
    analyseResponses: [jsonResponse(429, { error: 'quota' }), jsonResponse(429, { error: 'quota' })],
  });
  const { config, warnings } = baseConfig();

  await assert.rejects(verifyRealAnalysisPath(config), /analyseVideo returned HTTP 429 on attempt 2\/2/);
  assert.equal(warnings.length, 1);
  assert.equal(analyseCalls(calls).length, 2);
});

test('verifyRealAnalysisPath does not retry a client error', async (t) => {
  const calls = mockBackend(t, { analyseResponses: [jsonResponse(400, { error: 'Invalid gcsUri' })] });
  const { config, warnings, sleeps } = baseConfig();

  await assert.rejects(verifyRealAnalysisPath(config), /analyseVideo returned HTTP 400 on attempt 1\/2/);
  assert.deepEqual(warnings, []);
  assert.deepEqual(sleeps, []);
  assert.equal(analyseCalls(calls).length, 1);
});

test('verifyRealAnalysisPath fails on a 200 whose payload breaks the schema, without retrying', async (t) => {
  const calls = mockBackend(t, {
    analyseResponses: [jsonResponse(200, { ...VALID_PAYLOAD, confidence_score: 7 })],
  });
  const { config } = baseConfig();

  await assert.rejects(verifyRealAnalysisPath(config), /schema check \(invalid_confidence_score\)/);
  assert.equal(analyseCalls(calls).length, 1);
});

test('verifyRealAnalysisPath fails on a non-JSON 200', async (t) => {
  mockBackend(t, {
    analyseResponses: [new Response('<html>oops</html>', { status: 200, headers: { 'content-type': 'text/html' } })],
  });
  const { config } = baseConfig();

  await assert.rejects(verifyRealAnalysisPath(config), /returned text\/html instead of JSON/);
});

test('verifyRealAnalysisPath warns, but passes, on an unknown persona label', async (t) => {
  mockBackend(t, {
    analyseResponses: [jsonResponse(200, { ...VALID_PAYLOAD, persona_type: 'The Sleepy Loaf' })],
  });
  const { config, warnings } = baseConfig();

  const result = await verifyRealAnalysisPath(config);

  assert.equal(result.personaType, 'The Sleepy Loaf');
  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /unknown persona_type "The Sleepy Loaf"/);
});

test('verifyRealAnalysisPath stops before analysis when the upload fails', async (t) => {
  const calls = mockBackend(t, { analyseResponses: [], uploadStatus: 403 });
  const { config } = baseConfig();

  await assert.rejects(verifyRealAnalysisPath(config), /Signed URL upload returned HTTP 403/);
  assert.equal(analyseCalls(calls).length, 0);
});

test('verifyRealAnalysisPath stops when getSignedUploadURL is refused', async (t) => {
  const calls = mockBackend(t, { analyseResponses: [], signedStatus: 401 });
  const { config } = baseConfig();

  await assert.rejects(verifyRealAnalysisPath(config), /getSignedUploadURL returned HTTP 401/);
  assert.deepEqual(calls.map((call) => call.url), [SIGNED_URL_ENDPOINT]);
});
