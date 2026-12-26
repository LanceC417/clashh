import { Proxy, ProxyGroup } from 'proxy_core';

export interface GroupRoute {
  main: boolean;
  pinned: boolean;
  canPin: boolean;
  follows: boolean;
  followers: number;
  exit: string;
  dynamic: boolean;
}

export interface MainProxyPlan {
  groups: ProxyGroup[];
  routes: Map<string, GroupRoute>;
  main: string;
}

// Propagate reachability backwards once. Direct-only wrappers and cycles without
// a usable endpoint cannot become the main selector.
function chooseMain(groups: ProxyGroup[], proxies: Record<string, Proxy>, pinned: string,
  match: string, eligible: Set<string>): string {
  const parents = new Map<string, Set<string>>();
  const selected = new Map<string, number>();
  const reachable = new Set<string>();
  const queue: string[] = [];
  const names = new Set<string>(groups.map((g: ProxyGroup) => g.name));
  const special: string[] = ['Direct', 'Reject', 'RejectDrop', 'Pass', 'Compatible', 'Dns'];
  for (const g of groups) {
    if (g.now && names.has(g.now) && g.now !== g.name) {
      selected.set(g.now, (selected.get(g.now) ?? 0) + 1);
    }
    for (const child of g.all) {
      if (child === g.name || child === 'GLOBAL') continue;
      if (names.has(child)) {
        const refs = parents.get(child) ?? new Set<string>();
        refs.add(g.name);
        parents.set(child, refs);
      } else if (!reachable.has(g.name) && proxies[child]?.type &&
        !special.includes(proxies[child].type) && !['DIRECT', 'REJECT', 'REJECT-DROP', 'PASS'].includes(child)) {
        reachable.add(g.name);
        queue.push(g.name);
      }
    }
  }
  for (let i = 0; i < queue.length; i++) {
    parents.get(queue[i])?.forEach((name: string) => {
      if (!reachable.has(name)) {
        reachable.add(name);
        queue.push(name);
      }
    });
  }
  let best = '';
  let active = 0;
  let refs = 0;
  let fallback = false;
  for (const g of groups) {
    if (g.type !== 'Selector' || !reachable.has(g.name)) continue;
    eligible.add(g.name);
    const a = selected.get(g.name) ?? 0;
    const r = parents.get(g.name)?.size ?? 0;
    const m = g.name === match;
    if (a > active || (a === active && (r > refs || (r === refs && m && !fallback)))) {
      best = g.name;
      active = a;
      refs = r;
      fallback = m;
    } else if (a === active && r === refs && m === fallback) {
      best = '';
    }
  }
  return eligible.has(pinned) ? pinned : best;
}

// A node-only subscription still has mihomo's GLOBAL selector. Never treat it
// as an active rule route or offer a policy-only selector as a proxy list.
export function standaloneGlobal(groups: ProxyGroup[], proxies: Record<string, Proxy>): ProxyGroup | undefined {
  if (groups.length !== 1) return undefined;
  const group = groups[0];
  if (group.name !== 'GLOBAL' || group.type !== 'Selector' || !Array.isArray(group.all)) return undefined;
  const policies: string[] = ['Direct', 'Reject', 'RejectDrop', 'Pass', 'PassRule', 'Compatible', 'Dns'];
  return group.all.some((name: string): boolean => name !== 'GLOBAL' && !!proxies[name]?.type &&
    !policies.includes(proxies[name].type)) ? group : undefined;
}

export function mainProxyPlan(groups: ProxyGroup[], proxies: Record<string, Proxy>, mode: string,
  pinned: string, match: string, pickingGlobal: boolean = false): MainProxyPlan {
  const routes = new Map<string, GroupRoute>();
  const global = mode === 'global';
  const selector = global ? undefined : standaloneGlobal(groups, proxies);
  if (mode === 'direct' && !(pickingGlobal && selector)) return { groups: [], routes, main: '' };
  const available = groups.filter((g: ProxyGroup) => g.name !== 'GLOBAL');
  const eligible = new Set<string>();
  const main = global ? 'GLOBAL' : chooseMain(available, proxies, pinned, match, eligible);
  const ordered: ProxyGroup[] = [];
  const byName = new Map<string, ProxyGroup>();
  for (const g of groups) {
    byName.set(g.name, g);
    if (g.name === main) ordered.push(g);
  }
  if (selector) ordered.push(selector);
  if (!global) ordered.push(...available.filter((g: ProxyGroup) => g.name !== main));
  let followers = 0;
  // In global mode keep nested selectors on the active path accessible.
  const path = new Set<string>();
  for (let i = 0; i < ordered.length; i++) {
    const g = ordered[i];
    const seen = new Set<string>();
    let cursor = g;
    let exit = '';
    let dynamic = false;
    while (!seen.has(cursor.name)) {
      seen.add(cursor.name);
      if (cursor.type === 'LoadBalance' || cursor.type === 'Relay') {
        dynamic = true;
        break;
      }
      const next = cursor.now ?? '';
      if (!next) break;
      const nested = byName.get(next);
      if (!nested) {
        if (proxies[next]?.type || ['DIRECT', 'REJECT', 'REJECT-DROP', 'PASS'].includes(next)) exit = next;
        break;
      }
      if (global && i === 0 && !seen.has(next) && !path.has(next)) {
        path.add(next);
        ordered.push(nested);
      }
      cursor = nested;
    }
    const follows = g.name !== main && seen.has(main);
    if (follows) followers++;
    routes.set(g.name, { main: g.name === main, pinned: !global && g.name === pinned && main === pinned,
      canPin: eligible.has(g.name), follows, followers: 0, exit, dynamic });
  }
  const root = routes.get(main);
  if (root) root.followers = followers;
  return { groups: ordered, routes, main };
}
