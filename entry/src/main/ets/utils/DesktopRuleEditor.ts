/** Small structured editor for common rules. Advanced syntax remains available in the text editor. */
export const DESKTOP_RULE_TYPES: string[] = [
  'DOMAIN', 'DOMAIN-SUFFIX', 'DOMAIN-KEYWORD', 'IP-CIDR', 'IP-CIDR6', 'SRC-IP-CIDR', 'DST-PORT', 'SRC-PORT', 'RULE-SET', 'MATCH'
];
export interface DesktopEditableRule { type: string; value: string; target: string; }
export function buildDesktopRule(type: string, value: string, target: string, targets: string[]): string {
  const kind = type.trim().toUpperCase();
  const match = value.trim();
  const destination = target.trim();
  if (DESKTOP_RULE_TYPES.indexOf(kind) < 0 || targets.indexOf(destination) < 0 || /[,\r\n\x00]/.test(destination)) {
    throw new Error('DESKTOP_RULE_TARGET_INVALID');
  }
  if (kind === 'MATCH') return 'MATCH,' + destination;
  if (match.length === 0 || match.length > 512 || /[,\r\n\x00]/.test(match)) throw new Error('DESKTOP_RULE_VALUE_INVALID');
  if (kind.endsWith('-PORT') && !/^\d{1,5}(-\d{1,5})?$/.test(match)) throw new Error('DESKTOP_RULE_PORT_INVALID');
  if (kind.endsWith('-PORT')) {
    const ports = match.split('-').map((part: string): number => Number(part));
    if (ports.some((port: number): boolean => port < 1 || port > 65535) || ports.length === 2 && ports[0] > ports[1]) {
      throw new Error('DESKTOP_RULE_PORT_INVALID');
    }
  }
  return kind + ',' + match + ',' + destination;
}
export function parseDesktopEditableRule(line: string): DesktopEditableRule | undefined {
  const parts = line.split(',').map((part: string): string => part.trim());
  const type = parts[0].toUpperCase();
  if (DESKTOP_RULE_TYPES.indexOf(type) < 0) return undefined;
  if (type === 'MATCH' && parts.length === 2) return { type: type, value: '', target: parts[1] };
  if (parts.length !== 3) return undefined;
  return { type: type, value: parts[1], target: parts[2] };
}
export function splitDesktopRules(text: string): string[] {
  return text.split('\n').map((line: string): string => line.trim()).filter((line: string): boolean => line.length > 0);
}
export function replaceDesktopRule(lines: string[], index: number, rule: string): string[] {
  if (lines.length >= 2000 && index < 0) throw new Error('DESKTOP_RULE_LIMIT');
  if (index < -1 || index >= lines.length) throw new Error('DESKTOP_RULE_INDEX_INVALID');
  const next = lines.slice();
  if (next.some((line: string, i: number): boolean => line === rule && i !== index)) throw new Error('DESKTOP_RULE_DUPLICATE');
  if (index === -1) next.push(rule); else next[index] = rule;
  return next;
}
export function moveDesktopRule(lines: string[], index: number, delta: number): string[] {
  const destination = index + delta;
  if ((delta !== -1 && delta !== 1) || index < 0 || index >= lines.length || destination < 0 || destination >= lines.length) {
    throw new Error('DESKTOP_RULE_INDEX_INVALID');
  }
  const next = lines.slice();
  const displaced = next[destination]; next[destination] = next[index]; next[index] = displaced;
  return next;
}
