/** PC rule override only: keeps network/listener policy, raw subscription and other YAML fields untouched. */
export function validDesktopRuleOverride(value: Object | undefined): boolean {
  if (value === undefined) return true;
  if (!Array.isArray(value) || value.length > 2000) return false;
  for (const item of value) {
    if (typeof item !== 'string' || item.trim().length === 0 || item.length > 1024 || /[\r\n\x00]/.test(item)) return false;
  }
  return true;
}

export function applyDesktopRuleOverride(root: Record<string, Object | undefined>, rules: string[] | undefined): void {
  if (!validDesktopRuleOverride(rules)) throw new Error('DESKTOP_RULE_OVERRIDE_INVALID');
  if (rules !== undefined) root['rules'] = rules.slice();
}
