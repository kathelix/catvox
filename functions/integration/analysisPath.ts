import { randomUUID } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

// One real scan through the deployed backend, the way the app makes it:
// getSignedUploadURL, a PUT of the clip to the signed URL, then analyseVideo,
// which calls Gemini on Vertex AI. It turns a retired or unreachable model,
// a wrong Vertex location or a missing bucket grant red here, before
// deploy-prod, instead of in users' scans.

export const ANALYSIS_FIXTURE_FILENAME = 'analysis-path.mov';
export const ANALYSIS_FIXTURE_CONTENT_TYPE = 'video/quicktime';
export const ANALYSIS_RETRY_DELAY_MS = 15_000;

const PAYLOAD_STRING_FIELDS = [
  'primary_emotion',
  'analysis',
  'persona_type',
  'cat_thought',
  'owner_tip',
] as const;

// Persona labels the app maps (CatVox/Models/CatPersona.swift rawValues).
// An unknown label still works in the app (it falls back to a default), so a
// mismatch is reported as a warning, not a failure.
export const KNOWN_PERSONAS: ReadonlySet<string> = new Set([
  'The Grumpy Boss',
  'The Existential Philosopher',
  'The Chaotic Hunter',
  'The Dramatic Diva',
  'The Affectionate Sweetheart',
  'The Secret Agent',
]);

export type AnalysisPathConfig = {
  signedUrlEndpoint: string;
  analyseEndpoint: string;
  appCheckToken: string;
  userId: string;
  fixture: Buffer;
  retryDelayMs?: number;
  log?: (message: string) => void;
  warn?: (message: string) => void;
  sleep?: (ms: number) => Promise<void>;
  newRequestId?: () => string;
};

export type AnalysisPathResult = {
  gcsUri: string;
  attempts: number;
  latencyMs: number;
  primaryEmotion: string;
  personaType: string;
  confidenceScore: number;
};

type SignedUploadResponseBody = {
  signedUrl?: unknown;
  gcsUri?: unknown;
};

// Vertex quota (429) and transient backend or model failures (5xx, including
// the backend's controlled 502 for a malformed model response) get one retry,
// because this job gates the protected deploy.
export function isRetryableAnalysisStatus(status: number): boolean {
  return status === 429 || (status >= 500 && status <= 599);
}

export function analysisPayloadIssues(value: unknown): string[] {
  if (typeof value !== 'object' || value === null || Array.isArray(value)) {
    return ['payload_not_object'];
  }

  const payload = value as Record<string, unknown>;
  const issues: string[] = [];

  for (const key of PAYLOAD_STRING_FIELDS) {
    const field = payload[key];
    if (typeof field !== 'string' || field.trim().length === 0) {
      issues.push(`invalid_${key}`);
    }
  }

  const score = payload.confidence_score;
  if (typeof score !== 'number' || !Number.isFinite(score) || score < 0 || score > 1) {
    issues.push('invalid_confidence_score');
  }

  return issues;
}

export function analysisFixturePath(baseDir: string = __dirname): string {
  const candidates = [
    join(baseDir, '../../integration/fixtures', ANALYSIS_FIXTURE_FILENAME),
    join(baseDir, 'fixtures', ANALYSIS_FIXTURE_FILENAME),
  ];
  const found = candidates.find((candidate) => existsSync(candidate));
  if (!found) {
    throw new Error(`Unable to locate integration fixture ${ANALYSIS_FIXTURE_FILENAME}`);
  }

  return found;
}

export function readAnalysisFixture(baseDir: string = __dirname): Buffer {
  return readFileSync(analysisFixturePath(baseDir));
}

function parseJson(rawBody: string, label: string): unknown {
  try {
    return JSON.parse(rawBody) as unknown;
  } catch {
    throw new Error(`${label} response body was not JSON: ${rawBody.slice(0, 500)}`);
  }
}

async function requestSignedUpload(config: AnalysisPathConfig): Promise<{ signedUrl: string; gcsUri: string }> {
  const response = await fetch(config.signedUrlEndpoint, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'X-Firebase-AppCheck': config.appCheckToken,
    },
    body: JSON.stringify({
      filename: ANALYSIS_FIXTURE_FILENAME,
      contentType: ANALYSIS_FIXTURE_CONTENT_TYPE,
      userId: config.userId,
    }),
  });
  const rawBody = await response.text();
  if (response.status !== 200) {
    throw new Error(`getSignedUploadURL returned HTTP ${response.status}: ${rawBody.slice(0, 500)}`);
  }

  const body = parseJson(rawBody, 'getSignedUploadURL') as SignedUploadResponseBody;
  if (typeof body.signedUrl !== 'string' || typeof body.gcsUri !== 'string') {
    throw new Error(`getSignedUploadURL response lacked signedUrl or gcsUri: ${rawBody.slice(0, 500)}`);
  }

  return { signedUrl: body.signedUrl, gcsUri: body.gcsUri };
}

async function uploadFixture(signedUrl: string, fixture: Buffer): Promise<void> {
  // No App Check header here: the app never sends one to the signed GCS URL.
  const response = await fetch(signedUrl, {
    method: 'PUT',
    headers: { 'Content-Type': ANALYSIS_FIXTURE_CONTENT_TYPE },
    // fetch's BodyInit typing takes a Uint8Array over an ArrayBuffer, not a Buffer.
    body: Uint8Array.from(fixture),
  });
  if (!response.ok) {
    const rawBody = await response.text();
    throw new Error(`Signed URL upload returned HTTP ${response.status}: ${rawBody.slice(0, 500)}`);
  }
}

async function postAnalyse(
  config: AnalysisPathConfig,
  gcsUri: string,
  analysisRequestId: string
): Promise<{ status: number; rawBody: string; contentType: string }> {
  const response = await fetch(config.analyseEndpoint, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'X-Firebase-AppCheck': config.appCheckToken,
    },
    body: JSON.stringify({ gcsUri, userId: config.userId, analysisRequestId }),
  });

  return {
    status: response.status,
    rawBody: await response.text(),
    contentType: response.headers.get('content-type') || '',
  };
}

export async function verifyRealAnalysisPath(config: AnalysisPathConfig): Promise<AnalysisPathResult> {
  const log = config.log ?? ((message: string) => console.log(message));
  const warn = config.warn ?? ((message: string) => console.warn(message));
  const sleep = config.sleep ?? ((ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms)));
  const newRequestId = config.newRequestId ?? randomUUID;
  const retryDelayMs = config.retryDelayMs ?? ANALYSIS_RETRY_DELAY_MS;

  const { signedUrl, gcsUri } = await requestSignedUpload(config);
  await uploadFixture(signedUrl, config.fixture);
  log(`Analysis fixture uploaded: ${gcsUri} (${config.fixture.length} bytes)`);

  const maxAttempts = 2;
  for (let attempt = 1; attempt <= maxAttempts; attempt += 1) {
    // A fresh request ID per attempt: a failed analysis releases its quota
    // reservation, and the retry must not collide with it.
    const started = Date.now();
    const result = await postAnalyse(config, gcsUri, newRequestId());
    const latencyMs = Date.now() - started;

    if (isRetryableAnalysisStatus(result.status) && attempt < maxAttempts) {
      warn(
        `analyseVideo returned HTTP ${result.status} after ${latencyMs} ms; ` +
        `retrying once in ${Math.round(retryDelayMs / 1000)} s. Body: ${result.rawBody.slice(0, 300)}`
      );
      await sleep(retryDelayMs);
      continue;
    }

    if (result.status !== 200) {
      throw new Error(
        `analyseVideo returned HTTP ${result.status} on attempt ${attempt}/${maxAttempts}: ` +
        result.rawBody.slice(0, 500)
      );
    }

    if (!result.contentType.includes('application/json')) {
      throw new Error(`analyseVideo returned ${result.contentType || '(missing)'} instead of JSON`);
    }

    const payload = parseJson(result.rawBody, 'analyseVideo');
    const issues = analysisPayloadIssues(payload);
    if (issues.length > 0) {
      throw new Error(`analyseVideo payload failed the schema check (${issues.join(', ')}): ${result.rawBody.slice(0, 500)}`);
    }

    const valid = payload as Record<string, string | number>;
    const personaType = String(valid.persona_type);
    if (!KNOWN_PERSONAS.has(personaType)) {
      warn(`analyseVideo returned an unknown persona_type "${personaType}"; the app shows its default persona for it`);
    }

    return {
      gcsUri,
      attempts: attempt,
      latencyMs,
      primaryEmotion: String(valid.primary_emotion),
      personaType,
      confidenceScore: Number(valid.confidence_score),
    };
  }

  throw new Error('analyseVideo retry loop ended without a result');
}
