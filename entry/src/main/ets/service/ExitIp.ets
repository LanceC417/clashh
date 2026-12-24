import { http, connection } from '@kit.NetworkKit';

// The current TUN installs only the IPv4 default route.
export function parseExitIp(body: string): string {
  const ip = body.trim();
  const parts = ip.split('.');
  if (parts.length !== 4 || !parts.every((part: string) =>
    /^(0|[1-9][0-9]{0,2})$/.test(part) && Number(part) <= 255)) {
    throw new Error('Invalid IPv4 response');
  }
  return ip;
}

export interface ExitInfo {
  ip: string;
  location: string;
  place: string;
  flag: string;
  asn: string;
  isp: string;
}

interface NetworkInfo {
  isp?: string;
  org?: string;
  asn?: number;
}

interface LookupResponse {
  ip: string;
  success: boolean;
  country?: string;
  country_code?: string;
  region?: string;
  city?: string;
  connection?: NetworkInfo;
}

function label(value?: string): string {
  return typeof value === 'string' ? value.trim().replace(/[\r\n\t]/g, ' ').slice(0, 100) : '';
}

export function parseExitInfo(body: string): ExitInfo {
  const result = JSON.parse(body) as LookupResponse;
  if (result?.success !== true || typeof result.ip !== 'string') throw new Error('Invalid lookup response');
  const places = [label(result.country), label(result.region), label(result.city)];
  const location = places.filter((place: string, i: number) => !!place && places.indexOf(place) === i).join(' · ');
  // Use the observed country, never the name or emoji of the selected proxy.
  const code = label(result.country_code).toUpperCase();
  const flag = /^[A-Z]{2}$/.test(code) ?
    String.fromCodePoint(0x1F1E6 + code.charCodeAt(0) - 65, 0x1F1E6 + code.charCodeAt(1) - 65) : '🌐';
  const city = places[2];
  const country = places[0];
  const place = country && city && city !== country ? country + ' · ' + city : country || city || places[1];
  const network = result.connection;
  const isp = label(network?.isp) || label(network?.org);
  const asn = network?.asn;
  const suffix = typeof asn === 'number' && Number.isInteger(asn) && asn > 0 ? 'AS' + String(asn) : '';
  return { ip: parseExitIp(result.ip), location, place, flag, isp, asn: suffix };
}

export async function queryExitIp(backup: boolean = false, english: boolean = false, desktopPort: number = -1): Promise<ExitInfo> {
  try {
    const request = http.createHttp();
    try {
      const url = backup ? 'https://checkip.amazonaws.com' : 'https://ipwho.is/?lang=' + (english ? 'en' : 'zh-CN');
      const opts: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        // A socket opened before a mode or node change may still use the old exit.
        usingCache: false,
        usingProtocol: http.HttpProtocol.HTTP1_1,
        reuseConnections: false,
        maxRedirects: 0,
        connectTimeout: 6000,
        readTimeout: 8000,
        header: { 'Cache-Control': 'no-store', 'Connection': 'close' }
      };
      // 桌面回环代理显式走当前接入端口；TUN 使用系统接管路径，不跟随其它系统代理。
      if (desktopPort >= 0) {
        if (desktopPort === 0) opts.usingProxy = false;
        else {
          if (!Number.isInteger(desktopPort) || desktopPort > 65535) throw new Error('Invalid proxy port');
          const proxy: connection.HttpProxy = { host: '127.0.0.1', port: desktopPort, exclusionList: [] };
          opts.usingProxy = proxy;
        }
        opts.maxLimit = 128 * 1024;
      }
      const result = await request.request(url, opts);
      if (result.responseCode !== 200 || typeof result.result !== 'string') throw new Error('IP check failed');
      if (backup) return { ip: parseExitIp(result.result), location: '', place: '', flag: '🌐', isp: '', asn: '' };
      return parseExitInfo(result.result);
    } finally {
      request.destroy();
    }
  } catch (error) {
    throw error as Error;
  }
}


// Owned by HomePage, since LazyForEach may recycle the overview during selection.
export class ExitCheckState {
  info?: ExitInfo;
  checked: string = '';
  busy: boolean = false;
  failed: boolean = false;
  backup: boolean = false;
}

export class ExitChecker {
  private epoch: number = 0;
  private timer: number = -1;
  onChange: (state: ExitCheckState) => void = () => {};

  reset(): void {
    this.epoch++;
    if (this.timer !== -1) clearTimeout(this.timer);
    this.timer = -1;
    this.onChange(new ExitCheckState());
  }

  onNodeChanged(enabled: boolean, english: boolean): void {
    // Always invalidate the old exit, even when the next check must be manual.
    this.reset();
    if (!enabled) return;
    this.timer = setTimeout(() => {
      this.timer = -1;
      void this.run(false, english);
    }, 450);
  }

  async run(backup: boolean, english: boolean): Promise<void> {
    this.reset();
    const epoch = this.epoch;
    const loading = new ExitCheckState();
    loading.busy = true;
    loading.backup = backup;
    this.onChange(loading);
    const state = new ExitCheckState();
    state.backup = backup;
    try {
      state.info = await queryExitIp(backup, english);
      state.checked = new Date().toTimeString().slice(0, 8);
    } catch (_) {
      state.failed = true;
    }
    if (epoch === this.epoch) this.onChange(state);
  }
}
