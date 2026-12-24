/** Only confirmed non-listener settings are overridable per profile. Runtime safety policy remains final. */
export function validDesktopConfigOverride(value: Object | undefined): boolean {
  if (value === undefined) return true;
  if (value === null || typeof value !== 'object' || Array.isArray(value)) return false;
  const map = value as Record<string, Object | undefined>;
  for (const key of Object.keys(map)) {
    if (key === 'log-level') {
      if (typeof map[key] !== 'string' || ['silent', 'error', 'warning', 'info', 'debug'].indexOf(map[key] as string) < 0) return false;
    } else if (key === 'unified-delay') {
      if (typeof map[key] !== 'boolean') return false;
    } else return false;
  }
  return true;
}
export function applyDesktopConfigOverride(root: Record<string, Object | undefined>, override: Record<string, Object | undefined> | undefined): void {
  if (!validDesktopConfigOverride(override)) throw new Error('DESKTOP_CONFIG_OVERRIDE_INVALID');
  if (override !== undefined) for (const key of Object.keys(override)) root[key] = override[key];
}
