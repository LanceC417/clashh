// Timeout does not cancel the platform call. Its late result cannot continue this start attempt.
export async function runVpnStepBeforeDeadline(step: () => Promise<void>, durationMs: number): Promise<boolean> {
  let timer: number = -1;
  const deadline: Promise<boolean> = new Promise<boolean>((resolve) => {
    timer = setTimeout(() => { resolve(false); }, durationMs);
  });
  try {
    const operation: Promise<boolean> = step().then(() => true);
    return await Promise.race([operation, deadline]);
  } finally {
    clearTimeout(timer);
  }
}
