// DesktopPrivacy：桌面端专用的严格脱敏。仅输出固定白名单词与占位符，不对不可信原文做"尽力替换"。
// 不修改手机端共用的 DiagSanitize，避免改变既有手机日志展示与兼容行为。

export const DIAG_OMITTED_ZH: string = '[已省略]';
export const DIAG_OMITTED_EN: string = '[omitted]';

// 仅允许固定日志词汇；数值、地址、域名、节点名、URI、凭据等一律折叠为占位符。
const SAFE_LOG_WORDS: string[] = [
  'debug', 'trace', 'info', 'warn', 'warning', 'error', 'fatal',
  'rule', 'tcp', 'udp', 'dns', 'use', 'default', 'rules', 'match', 'using',
  'auth', 'success', 'from', 'to', 'via', 'sniff', 'sniffing',
  'proxy', 'direct', 'reject', 'dial', 'ok', 'accepted', 'closed',
  'connected', 'disconnected', 'failed', 'failure', 'timeout', 'connection', 'connections',
  'completed', 'with', 'out', 'in', 'is', 'and', 'or'
];

function isSafeLogWord(word: string): boolean {
  return SAFE_LOG_WORDS.indexOf(word.toLowerCase()) >= 0;
}

/** 脱敏显示：只保留白名单协议/级别词汇，其他内容不可逆地折叠；关闭脱敏时才允许显示原文。 */
export function redactDesktopLogPayload(payload: string, lang: string = 'zh'): string {
  const redacted: string = lang === 'en' ? '[redacted]' : '[已脱敏]';
  if (payload.length === 0) return '';
  const tokens: RegExpMatchArray | null = payload.match(/[A-Za-z]{1,24}/g);
  if (tokens === null || tokens.length === 0) return redacted;
  const output: string[] = [];
  let previousRedacted: boolean = false;
  for (let i = 0; i < tokens.length; i++) {
    const token: string = tokens[i];
    if (isSafeLogWord(token)) {
      output.push(token.toLowerCase());
      previousRedacted = false;
    } else if (!previousRedacted) {
      output.push(redacted);
      previousRedacted = true;
    }
  }
  const text: string = output.length > 0 ? output.join(' ') : redacted;
  return text.length > 400 ? text.substring(0, 400) + ' …' : text;
}

/** 内核版本只接受有界 ASCII 标识符，不接受空格/URI/凭据形状。 */
export function safeDiagnosticVersion(value: string): string {
  return /^[A-Za-z0-9][A-Za-z0-9._+-]{0,79}$/.test(value) ? value : '';
}

/** 错误仅保留显式全大写错误码；其余错误正文（可能含目标、节点或凭据）完全省略。 */
export function safeDiagnosticError(value: string): string {
  return /^[A-Z][A-Z0-9_]{1,63}$/.test(value) ? value : '';
}
