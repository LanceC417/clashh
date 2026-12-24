/** Display-only redaction. Never used to build or apply a real configuration. */
const SECRET_KEY: RegExp = /password|passwd|secret|token|uuid|(?:private|public|pre.?shared|api|access|client|encryption|auth).?key|short.?id|client.?id|username|^user$|auth|cookie|header|credential|^psk$|^key$|^obfs$|^id$|server|url|^path$|^sni$|^host$|postLoadDnsOverride/i;
export function redactDesktopConfig(value: Object | undefined, key: string = ''): Object | undefined {
  if (SECRET_KEY.test(key) && value !== undefined && value !== null && value !== '') return '••••';
  if (Array.isArray(value)) return value.map((item: Object): Object | undefined => redactDesktopConfig(item));
  if (value !== undefined && value !== null && typeof value === 'object') {
    const source = value as Record<string, Object | undefined>;
    const result: Record<string, Object | undefined> = {};
    for (const field of Object.keys(source)) result[field] = redactDesktopConfig(source[field], field);
    return result;
  }
  if (typeof value === 'string' && /[a-z][a-z0-9+.-]*:\/\//i.test(value)) return '••••';
  return value;
}
/** Stable, bounded top-level diff; nested values remain visible in both JSON previews. */
export function desktopConfigDiff(source: Record<string, Object | undefined>, prepared: Record<string, Object | undefined>): string {
  const lines: string[] = [];
  const keys: string[] = Object.keys(source).concat(Object.keys(prepared).filter((key: string): boolean => Object.keys(source).indexOf(key) < 0)).sort();
  for (const key of keys) {
    if (JSON.stringify(source[key]) === JSON.stringify(prepared[key])) continue;
    lines.push('[' + key + ']');
    lines.push('- ' + (JSON.stringify(source[key]) ?? '(absent)'));
    lines.push('+ ' + (JSON.stringify(prepared[key]) ?? '(absent)'));
  }
  return lines.length > 0 ? lines.join('\n') : '(no visible differences)';
}
