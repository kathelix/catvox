export type TemporaryDoc = {
  // Shown in the log when the delete fails, so name the document's path: an
  // operator then has to delete it by hand.
  label: string;
  delete: () => Promise<unknown>;
};

export type CleanupConfig = {
  docs: TemporaryDoc[];
  terminate: () => Promise<unknown>;
  log?: (message: string) => void;
  logError?: (message: string, error: unknown) => void;
};

// Runs the checks, then always attempts every delete and closes the client.
// A cleanup failure fails a run that otherwise passed, because this suite gates
// the protected deploy and must not leave test data behind. When the checks
// failed too, their error is the one thrown and cleanup failures are logged.
export async function runWithCleanup<T>(
  checks: () => Promise<T>,
  config: CleanupConfig
): Promise<T> {
  let result: { ok: true; value: T } | { ok: false; error: unknown };
  try {
    result = { ok: true, value: await checks() };
  } catch (error: unknown) {
    result = { ok: false, error };
  }

  const failures = await cleanUp(config);

  if (!result.ok) {
    throw result.error;
  }
  if (failures.length > 0) {
    throw new Error(`Integration cleanup failed: ${failures.join('; ')}`);
  }

  return result.value;
}

async function cleanUp(config: CleanupConfig): Promise<string[]> {
  const log = config.log ?? ((message: string) => console.log(message));
  const logError = config.logError ??
    ((message: string, error: unknown) => console.error(message, error));
  const failures: string[] = [];

  const deletes = await Promise.allSettled(config.docs.map(async (doc) => doc.delete()));
  deletes.forEach((outcome, index) => {
    if (outcome.status === 'rejected') {
      const failure = `could not delete ${config.docs[index].label}`;
      failures.push(failure);
      logError(`Cleanup: ${failure}:`, outcome.reason);
    }
  });
  if (failures.length === 0) {
    log('Temporary Firestore docs deleted');
  }

  try {
    await config.terminate();
  } catch (error: unknown) {
    const failure = 'could not close the Firestore client';
    failures.push(failure);
    logError(`Cleanup: ${failure}:`, error);
  }

  return failures;
}
