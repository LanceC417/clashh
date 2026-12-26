import { common } from '@kit.AbilityKit';
import { ClashClient, ClashClientState, Proxy, ProxyGroup, RpcMethod } from 'proxy_core';
import {
  palette,
  DesktopPalette,
  L,
  modeLabel,
  formatBytes,
  formatTime,
  displayError
} from './DesktopKit';
import { desktopCore, DesktopCoreSnapshot, MULTIPLE_ACTIVE_EGRESSES } from './DesktopCoreService';
import {
  ProxyViewModel,
  DelayDisplay,
  DELAY_GOOD_MS,
  DELAY_FAIR_MS
} from '../viewmodel/ProxyViewModel';

/** QueryProviders 返回项的最小投影；只信任内核真实返回的字段，缺失即未知。 */
interface ProviderSubscriptionDto {
  upload?: number;
  download?: number;
  total?: number;
  expire?: number;
}

interface ProviderDto {
  name?: string;
  type?: string;
  vehicleType?: string;
  proxies?: string[];
  updatedAt?: string;
  subscriptionInfo?: ProviderSubscriptionDto | null;
}

interface ProviderView {
  name: string;
  kind: string;
  vehicle: string;
  nodeCountText: string;
  updatedText: string;
  trafficText: string;
}

/** 展示层的组投影，不修改 ViewModel 中内核返回的原始组。 */
interface GroupRow {
  name: string;
  type: string;
  now: string;
  members: string[];
  manual: boolean;
  totalCount: number;
}

const UNKNOWN_LATENCY_RANK: number = 999999999;
const KEY_SEPARATOR: string = '\u001f';
const ROW_SEPARATOR: string = '\u001e';

@Component
export struct ProxyPage {
  @Prop lang: string = 'zh';
  @Prop dark: boolean = false;
  @Prop fontScale: number = 1.0;
  @Prop compact: boolean = false;
  @Prop @Watch('handleActiveChange') active: boolean = true;
  // 不从父组件经 @Prop 传递原生 Context（对象会被观测包装，filesDir 等原生 getter 不可靠）；各页自行取宿主 UIAbility 上下文。
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  /** 可选跳转；只有父壳传入时才显示前往配置的真实入口。 */
  onNavigate: ((tab: string) => void) | undefined = undefined;

  // 真实代理数据模型（与移动端共用，不复制数据、不造假状态）。
  private vm: ProxyViewModel = new ProxyViewModel();
  @State groupsView: ProxyGroup[] = [];
  @State vmLoading: boolean = true;
  @State vmError: string = '';
  @State hasProfile: boolean = false;
  @State waitingForCore: boolean = false;
  @State modeView: string = 'rule';
  @State expandedKeys: string[] = [];
  @State testingKeys: string[] = [];
  @State vmTestingGroup: string = '';
  @State delayNow: number = Date.now();
  @State viewVersion: number = 0;
  @State viewReady: boolean = false;

  // 本地展示筛选（不改变内核配置）。
  @State keyword: string = '';
  @State sortKey: string = 'default';
  @State groupFilter: string = 'all';
  @State nodeFilter: string = 'all';

  // 页面级操作状态：仅用于禁用与展示进行中；成功/失败结果全部来自真实 RPC / VM。
  @State refreshingGroups: boolean = false;
  @State refreshError: string = '';
  @State pendingSelectGroup: string = '';
  @State pendingSelectNode: string = '';
  @State pendingTestNode: string = '';
  @State pendingGroupName: string = '';
  @State modePending: string = '';
  @State actionNotice: string = '';
  @State actionError: string = '';

  // 桌面核心单例的只读镜像：用于运行中连接提示与连接/断开期间的门控。
  @State corePhase: string = 'disconnected';
  @State coreConnections: number = 0;
  @State currentEgress: string = '';

  // 订阅资源（真实 QueryProviders RPC 结果）。
  @State providerViews: ProviderView[] = [];
  @State providerLoading: boolean = false;
  @State providerLoaded: boolean = false;
  @State providerError: string = '';
  @State providerUpdatedAt: number = 0;
  /** 正在由内核同步更新的供应商名称；空串表示没有更新任务。 */
  @State updatingProvider: string = '';

  private readonly modeKeys: string[] = ['rule', 'global', 'direct'];
  private tickerId: number = -1;
  private refreshEpoch: number = 0;
  private providerEpoch: number = 0;
  private autoExpandedProfile: string = '';
  private providerProfileKey: string = '';
  private disposed: boolean = false;
  private coreListener: ((snap: DesktopCoreSnapshot) => void) | null = null;

  aboutToAppear(): void {
    this.context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.disposed = false;
    this.bindCore();
    this.vm.onChange = (): void => {
      this.syncViewState();
    };
    if (this.active) {
      this.beginActive();
    }
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.stopTicker();
    this.refreshEpoch++;
    this.providerEpoch++;
    this.refreshingGroups = false;
    this.providerLoading = false;
    this.vm.cancelRefresh();
    this.vm.cancelDelayTests();
    this.vm.onChange = null;
    if (this.coreListener !== null) {
      desktopCore.unsubscribe(this.coreListener);
      this.coreListener = null;
    }
  }

  private handleActiveChange(): void {
    if (this.disposed) return;
    if (this.active) {
      this.beginActive();
    } else {
      this.pausePage();
    }
  }

  private bindCore(): void {
    if (this.coreListener !== null) return;
    const listener: (snap: DesktopCoreSnapshot) => void = (snap: DesktopCoreSnapshot): void => {
      if (snap.phase !== this.corePhase && (snap.phase === 'connecting' || snap.phase === 'disconnecting' || snap.phase === 'error')) {
        this.vm.cancelDelayTests();
      }
      this.corePhase = snap.phase;
      this.coreConnections = snap.connections;
      this.currentEgress = snap.phase === 'connected' ? snap.currentNode : '';
    };
    this.coreListener = listener;
    desktopCore.subscribe(listener);
    const initial: DesktopCoreSnapshot = desktopCore.state();
    this.corePhase = initial.phase;
    this.coreConnections = initial.connections;
    this.currentEgress = initial.phase === 'connected' ? initial.currentNode : '';
  }

  private beginActive(): void {
    this.startTicker();
    void this.refreshGroups();
  }

  private pausePage(): void {
    this.stopTicker();
    this.refreshEpoch++;
    this.providerEpoch++;
    this.refreshingGroups = false;
    this.providerLoading = false;
    this.vm.cancelRefresh();
    this.vm.cancelDelayTests();
  }

  private startTicker(): void {
    if (this.tickerId !== -1) return;
    this.tickerId = setInterval((): void => {
      this.delayNow = Date.now();
    }, 30000);
  }

  private stopTicker(): void {
    if (this.tickerId !== -1) {
      clearInterval(this.tickerId);
      this.tickerId = -1;
    }
  }

  /** VM 回调统一镜像；延迟与 testing 的推导仍由 ProxyViewModel 负责。 */
  private syncViewState(): void {
    this.groupsView = Array.from(this.vm.groups);
    this.modeView = this.vm.mode;
    this.vmLoading = this.vm.loading;
    this.vmError = this.vm.error;
    this.hasProfile = this.vm.hasProfile;
    this.waitingForCore = this.vm.waitingForCore;
    this.expandedKeys = Array.from(this.vm.expanded);
    this.testingKeys = Array.from(this.vm.testing);
    this.vmTestingGroup = this.vm.testingGroup;
    this.delayNow = Date.now();
    this.viewVersion++;
  }

  private refreshBusy(): boolean {
    return this.refreshingGroups || this.vmLoading;
  }

  private hasListError(): boolean {
    return this.vmError.length > 0 || this.refreshError.length > 0;
  }

  private primaryError(): string {
    return this.vmError.length > 0 ? this.vmError : this.refreshError;
  }

  private isCoreBusy(): boolean {
    return this.corePhase === 'connecting' || this.corePhase === 'disconnecting' || desktopCore.isBusy();
  }

  private isAnyTestRunning(): boolean {
    return this.testingKeys.length > 0 || this.vmTestingGroup.length > 0 ||
      this.pendingTestNode.length > 0 || this.pendingGroupName.length > 0;
  }

  /** 修改内核状态类操作共用的前置条件。 */
  private canOperate(): boolean {
    return this.active && this.hasProfile && !this.isCoreBusy() && !this.vmLoading &&
      !this.refreshingGroups && !this.waitingForCore && !this.hasListError() &&
      !this.isAnyTestRunning() && this.modePending.length === 0 && this.pendingSelectGroup.length === 0 &&
      this.updatingProvider.length === 0;
  }

  private canRefreshGroups(): boolean {
    return this.active && !this.refreshBusy() && !this.isCoreBusy() && !this.isAnyTestRunning() &&
      this.modePending.length === 0 && this.pendingSelectGroup.length === 0 && this.updatingProvider.length === 0;
  }

  private canRefreshProviders(): boolean {
    return this.active && this.hasProfile && this.vm.profileKey.length > 0 && !this.providerLoading &&
      !this.refreshBusy() && !this.isCoreBusy() && this.waitingForCore === false &&
      this.modePending.length === 0 && this.pendingSelectGroup.length === 0 && this.updatingProvider.length === 0;
  }

  private goConfig(): void {
    if (this.onNavigate !== undefined) {
      this.onNavigate('config');
    }
  }

  // ===== 真实数据加载 =====

  private async refreshGroups(): Promise<void> {
    if (!this.active || this.refreshingGroups || this.updatingProvider.length > 0) return;
    const epoch: number = ++this.refreshEpoch;
    this.refreshingGroups = true;
    this.refreshError = '';
    try {
      await this.vm.refresh(this.context, false, true);
      if (epoch !== this.refreshEpoch || !this.active) return;
      this.refreshError = '';
      if (this.vm.hasProfile) {
        if (this.vm.groups.length > 0 && this.vm.profileKey.length > 0 &&
          this.autoExpandedProfile !== this.vm.profileKey) {
          this.autoExpandedProfile = this.vm.profileKey;
          this.vm.ensureDefaultExpanded();
        }
      } else {
        this.resetProviders();
      }
      this.syncViewState();
    } catch (e) {
      if (epoch === this.refreshEpoch) {
        this.refreshError = displayError(e, this.lang);
        this.syncViewState();
      }
    } finally {
      if (epoch === this.refreshEpoch) {
        this.refreshingGroups = false;
        this.viewReady = true;
        this.syncViewState();
        if (this.active && this.vm.hasProfile && !this.providerLoading) {
          void this.loadProviders();
        }
      }
    }
  }

  private resetProviders(): void {
    this.providerEpoch++;
    this.providerProfileKey = '';
    this.providerViews = [];
    this.providerLoaded = false;
    this.providerLoading = false;
    this.providerError = '';
    this.providerUpdatedAt = 0;
  }

  /** 通过内核真实 RPC 重新读取外部资源列表；不把列表刷新当作订阅更新。 */
  private async loadProviders(): Promise<void> {
    if (!this.active || !this.vm.hasProfile || this.vm.profileKey.length === 0) return;
    const epoch: number = ++this.providerEpoch;
    const profileAtStart: string = this.vm.profileKey;
    this.providerLoading = true;
    this.providerError = '';
    if (this.providerProfileKey !== profileAtStart) {
      this.providerViews = [];
      this.providerLoaded = false;
      this.providerUpdatedAt = 0;
    }
    const client: ClashClient = ClashClient.getInstance();
    if (client.getState() !== ClashClientState.Connected) {
      if (epoch === this.providerEpoch) {
        this.providerViews = [];
        this.providerLoaded = false;
        this.providerProfileKey = '';
        this.providerUpdatedAt = 0;
        this.providerLoading = false;
        this.providerError = L(this.lang,
          '内核 RPC 尚未连接，无法读取订阅资源。请重试刷新代理列表。',
          'The core RPC is not connected yet, so subscription resources cannot be read. Refresh the proxy list and try again.');
      }
      return;
    }
    try {
      const raw: string = await client.request(RpcMethod.QueryProviders, [], 8000);
      if (epoch !== this.providerEpoch || !this.active || this.vm.profileKey !== profileAtStart) return;
      const trimmed: string = raw.trim();
      let parsed: ProviderDto[] = [];
      if (trimmed.length > 0 && trimmed !== 'null') {
        const value: ProviderDto[] = JSON.parse(trimmed) as ProviderDto[];
        if (!Array.isArray(value)) {
          throw new Error(L(this.lang, '内核返回的资源列表格式无效', 'The core returned an invalid provider list'));
        }
        parsed = value;
      }
      const next: ProviderView[] = [];
      for (let i = 0; i < parsed.length; i++) {
        const item: ProviderDto = parsed[i];
        const view: ProviderView | null = this.toProviderView(item);
        if (view !== null) next.push(view);
      }
      this.providerViews = next;
      this.providerLoaded = true;
      this.providerProfileKey = profileAtStart;
      this.providerUpdatedAt = Date.now();
    } catch (e) {
      if (epoch === this.providerEpoch) {
        this.providerViews = [];
        this.providerLoaded = false;
        this.providerProfileKey = '';
        this.providerUpdatedAt = 0;
        this.providerError = displayError(e, this.lang);
      }
    } finally {
      if (epoch === this.providerEpoch) {
        this.providerLoading = false;
      }
    }
  }

  private trafficNumber(value: number | undefined): number {
    return typeof value === 'number' && Number.isFinite(value) && value > 0 ? value : 0;
  }

  /** 只投影真实字段：零值时间、缺失的时间与配额都明确标记未知。 */
  private toProviderView(dto: ProviderDto): ProviderView | null {
    if (dto === null || dto === undefined) return null;
    const name: string = typeof dto.name === 'string' ? dto.name.trim() : '';
    if (name.length === 0) return null;
    const kind: string = typeof dto.type === 'string' ? dto.type : '';
    const vehicle: string = typeof dto.vehicleType === 'string' ? dto.vehicleType : '';
    const nodeCountText: string = Array.isArray(dto.proxies) ? dto.proxies.length.toString() :
      L(this.lang, '未知（内核未提供）', 'Unknown (not provided)');
    const rawUpdated: string = typeof dto.updatedAt === 'string' ? dto.updatedAt.trim() : '';
    const zeroTime: boolean = rawUpdated.length === 0 || rawUpdated === '0' ||
      rawUpdated.startsWith('0001-01-01') || rawUpdated.startsWith('1970-01-01');
    const updatedText: string = zeroTime ? L(this.lang, '未知（内核未提供）', 'Unknown (not provided)') :
      rawUpdated;
    let trafficText: string = L(this.lang, '未知（内核未提供）', 'Unknown (not provided)');
    const sub: ProviderSubscriptionDto | null | undefined = dto.subscriptionInfo;
    if (sub !== undefined && sub !== null) {
      const upload: number = this.trafficNumber(sub.upload);
      const download: number = this.trafficNumber(sub.download);
      const total: number = this.trafficNumber(sub.total);
      const used: number = upload + download;
      if (total > 0) {
        trafficText = formatBytes(used) + ' / ' + formatBytes(total);
      } else {
        trafficText = formatBytes(used) + L(this.lang, '（总量未知）', ' (total unknown)');
      }
    }
    const view: ProviderView = {
      name: name,
      kind: kind,
      vehicle: vehicle,
      nodeCountText: nodeCountText,
      updatedText: updatedText,
      trafficText: trafficText
    };
    return view;
  }

  private providerKindLabel(kind: string): string {
    const normalized: string = kind.toLowerCase();
    if (normalized === 'proxy') return L(this.lang, '代理', 'Proxy');
    if (normalized === 'rule') return L(this.lang, '规则', 'Rule');
    return kind.length > 0 ? kind : L(this.lang, '类型未知', 'Type unknown');
  }

  private providerVehicleLabel(vehicle: string): string {
    const normalized: string = vehicle.toUpperCase();
    if (normalized === 'HTTP') return L(this.lang, '远程订阅', 'Remote subscription');
    if (normalized === 'FILE') return L(this.lang, '本地文件', 'Local file');
    if (normalized === 'COMPATIBLE') return L(this.lang, '兼容提供者', 'Compatible');
    if (normalized === 'INLINE') return L(this.lang, '内联', 'Inline');
    return vehicle.length > 0 ? vehicle : L(this.lang, '来源未知', 'Source unknown');
  }

  /**
   * 内核 handleUpdateProvider 只对 ProxyProvider 执行真实拉取；其中仅 HTTP/File 有外部数据源。
   * Inline/Compatible 的 Update 不会重新拉取资源，不能伪装成“更新成功”，因此只说明真实语义。
   */
  private providerCanUpdate(provider: ProviderView): boolean {
    const kind: string = provider.kind.toLowerCase();
    const vehicle: string = provider.vehicle.toUpperCase();
    return kind === 'proxy' && (vehicle === 'HTTP' || vehicle === 'FILE');
  }

  private canUpdateProvider(provider: ProviderView): boolean {
    return this.providerCanUpdate(provider) && !this.providerLoading && this.updatingProvider.length === 0 &&
      this.canOperate();
  }

  private providerUpdateHint(provider: ProviderView): string {
    const kind: string = provider.kind.toLowerCase();
    const vehicle: string = provider.vehicle.toUpperCase();
    if (kind === 'rule') {
      return L(this.lang, '规则资源，当前内核更新接口不支持在此更新。',
        'Rule resource; the current kernel update RPC cannot update it here.');
    }
    if (kind !== 'proxy') {
      return L(this.lang, '未声明为可更新的代理资源，不提供更新操作。',
        'Not declared as an updatable proxy resource; no update action is available.');
    }
    if (vehicle === 'INLINE') {
      return L(this.lang, '内核内联定义，没有外部资源可更新。',
        'Defined inline in the core; there is no external resource to update.');
    }
    if (vehicle === 'COMPATIBLE') {
      return L(this.lang, '兼容提供者，内核不提供外部更新源。',
        'Compatible provider; the core has no external source to refresh.');
    }
    return L(this.lang, '内核未声明该来源支持更新，不提供更新操作。',
      'The core does not declare update support for this source; no update action is available.');
  }

  /** 真实 UpdateProvider：仅内核明确确认成功后才提示成功；随后回读资源列表与代理组/节点。 */
  private async updateProviderResource(provider: ProviderView): Promise<void> {
    if (!this.canUpdateProvider(provider)) return;
    const providerName: string = provider.name;
    this.actionNotice = '';
    this.actionError = '';
    this.updatingProvider = providerName;
    try {
      const groupsRefreshed: boolean = await this.vm.updateProvider(providerName);
      if (this.disposed) return;
      this.syncViewState();
      if (!this.active) {
        this.actionNotice = L(this.lang,
          '资源已更新：' + providerName + ' 已由内核确认。',
          'Resource updated: ' + providerName + ' was confirmed by the core.');
        return;
      }
      await this.loadProviders();
      if (this.disposed) return;
      const listLoaded: boolean = this.providerError.length === 0 && this.providerLoaded;
      if (groupsRefreshed && listLoaded) {
        this.actionNotice = L(this.lang,
          '资源更新成功：' + providerName + ' 已由内核确认，资源列表、代理组与节点已刷新。',
          'Resource updated: ' + providerName + ' was confirmed by the core; the resource list, proxy groups and nodes were refreshed.');
      } else {
        this.actionNotice = L(this.lang,
          '资源已更新：' + providerName + ' 已由内核确认。',
          'Resource updated: ' + providerName + ' was confirmed by the core.');
        let warning: string = '';
        if (!groupsRefreshed && !listLoaded) {
          warning = L(this.lang,
            '更新已生效，但回读代理组/节点与资源列表均失败，请稍后刷新列表。',
            'The update was confirmed, but refreshing proxy groups/nodes and the provider list both failed. Refresh the lists again later.');
        } else if (!groupsRefreshed) {
          warning = L(this.lang,
            '更新已生效，但回读代理组与节点失败，请稍后刷新列表。',
            'The update was confirmed, but refreshing proxy groups and nodes failed. Refresh the list again later.');
        } else {
          warning = L(this.lang,
            '更新已生效，但回读资源列表失败，请稍后重新读取列表。',
            'The update was confirmed, but refreshing the provider list failed. Reload the list again later.');
        }
        this.actionError = warning;
      }
    } catch (e) {
      if (!this.disposed) {
        this.actionError = L(this.lang, '更新资源失败：', 'Could not update resource: ') + displayError(e, this.lang);
        this.syncViewState();
      }
    } finally {
      if (!this.disposed && this.updatingProvider === providerName) {
        this.updatingProvider = '';
        this.syncViewState();
      }
    }
  }

  // ===== 展示筛选 / 排序 / 展开 =====

  private groupMembers(group: ProxyGroup): string[] {
    return Array.isArray(group.all) ? group.all.slice() : [];
  }

  private findVmGroup(name: string): ProxyGroup | undefined {
    for (let i = 0; i < this.groupsView.length; i++) {
      if (this.groupsView[i].name === name) return this.groupsView[i];
    }
    return undefined;
  }

  private compareNames(a: string, b: string): number {
    const al: string = a.toLowerCase();
    const bl: string = b.toLowerCase();
    if (al < bl) return -1;
    if (al > bl) return 1;
    if (a < b) return -1;
    if (a > b) return 1;
    return 0;
  }

  private latencyRank(name: string): number {
    const display: DelayDisplay = this.vm.delayDisplay(name, this.delayNow);
    if ((display.state === 'fresh' || display.state === 'stale') && display.value > 0) {
      return display.value;
    }
    return UNKNOWN_LATENCY_RANK;
  }

  private sortMembers(members: string[]): void {
    if (this.sortKey === 'name') {
      members.sort((a: string, b: string): number => this.compareNames(a, b));
    } else if (this.sortKey === 'latency') {
      members.sort((a: string, b: string): number => {
        const da: number = this.latencyRank(a);
        const db: number = this.latencyRank(b);
        if (da !== db) return da - db;
        return this.compareNames(a, b);
      });
    }
  }

  private groupLatencyRank(row: GroupRow): number {
    let best: number = UNKNOWN_LATENCY_RANK;
    for (let i = 0; i < row.members.length; i++) {
      const value: number = this.latencyRank(row.members[i]);
      if (value < best) best = value;
    }
    return best;
  }

  private sortGroups(rows: GroupRow[]): GroupRow[] {
    if (this.sortKey === 'name') {
      rows.sort((a: GroupRow, b: GroupRow): number => this.compareNames(a.name, b.name));
    } else if (this.sortKey === 'latency') {
      rows.sort((a: GroupRow, b: GroupRow): number => {
        const da: number = this.groupLatencyRank(a);
        const db: number = this.groupLatencyRank(b);
        if (da !== db) return da - db;
        return this.compareNames(a.name, b.name);
      });
    }
    return rows;
  }

  private matchesNodeFilter(name: string): boolean {
    if (this.nodeFilter === 'all') return true;
    if (this.nodeFilter === 'alive') {
      const info: Proxy | undefined = this.vm.proxies[name];
      return info !== undefined && info !== null && info.alive === true;
    }
    if (this.nodeFilter === 'timeout') {
      return this.vm.delayDisplay(name, this.delayNow).state === 'timeout';
    }
    return true;
  }

  private matchesGroupQuery(group: ProxyGroup, query: string): boolean {
    if (group.name.toLowerCase().includes(query)) return true;
    const members: string[] = this.groupMembers(group);
    for (let i = 0; i < members.length; i++) {
      if (members[i].toLowerCase().includes(query)) return true;
    }
    return false;
  }

  private updateSearch(value: string): void {
    this.keyword = value;
    const query: string = value.trim().toLowerCase();
    if (query.length === 0) return;
    for (let i = 0; i < this.groupsView.length; i++) {
      const group: ProxyGroup = this.groupsView[i];
      if (this.matchesGroupQuery(group, query) && !this.expandedKeys.includes(group.name)) {
        this.vm.toggleGroup(group.name);
      }
    }
    this.syncViewState();
  }

  private visibleGroups(): GroupRow[] {
    const rows: GroupRow[] = [];
    const query: string = this.keyword.trim().toLowerCase();
    const queryOn: boolean = query.length > 0;
    for (let i = 0; i < this.groupsView.length; i++) {
      const group: ProxyGroup = this.groupsView[i];
      const manual: boolean = group.type === 'Selector';
      if (this.groupFilter === 'manual' && !manual) continue;
      if (this.groupFilter === 'auto' && manual) continue;
      const all: string[] = this.groupMembers(group);
      const groupNameMatched: boolean = queryOn && group.name.toLowerCase().includes(query);
      const members: string[] = [];
      for (let j = 0; j < all.length; j++) {
        const nodeName: string = all[j];
        if (queryOn && !groupNameMatched && !nodeName.toLowerCase().includes(query)) continue;
        if (!this.matchesNodeFilter(nodeName)) continue;
        members.push(nodeName);
      }
      if (queryOn && !groupNameMatched && members.length === 0) continue;
      if (this.nodeFilter !== 'all' && members.length === 0) continue;
      this.sortMembers(members);
      const then: string = typeof group.now === 'string' ? group.now : '';
      const row: GroupRow = {
        name: group.name,
        type: group.type,
        now: then,
        members: members,
        manual: manual,
        totalCount: all.length
      };
      rows.push(row);
    }
    return this.sortGroups(rows);
  }

  private visibleNodeCount(): number {
    const rows: GroupRow[] = this.visibleGroups();
    let count: number = 0;
    for (let i = 0; i < rows.length; i++) count += rows[i].members.length;
    return count;
  }

  private hasDisplayFilter(): boolean {
    return this.keyword.trim().length > 0 || this.groupFilter !== 'all' || this.nodeFilter !== 'all';
  }

  private clearDisplayFilters(): void {
    this.keyword = '';
    this.groupFilter = 'all';
    this.nodeFilter = 'all';
  }

  private setDisplayFilter(kind: string, value: string): void {
    if (kind === 'group') this.groupFilter = value;
    else if (kind === 'node') this.nodeFilter = value;
    else if (kind === 'sort') this.sortKey = value;
  }

  private isExpanded(name: string): boolean {
    return this.expandedKeys.includes(name);
  }

  private toggleGroup(name: string): void {
    this.vm.toggleGroup(name);
    this.syncViewState();
  }

  private groupRowKey(row: GroupRow): string {
    return row.name + KEY_SEPARATOR + row.now + KEY_SEPARATOR + row.members.join(ROW_SEPARATOR);
  }

  private groupTypeLabel(type: string): string {
    if (type === 'Selector') return L(this.lang, '手动选择', 'Manual');
    if (type === 'URLTest') return L(this.lang, '自动测速', 'Auto latency');
    if (type === 'Fallback') return L(this.lang, '故障回退', 'Fallback');
    if (type === 'LoadBalance') return L(this.lang, '负载均衡', 'Load balance');
    if (type === 'Relay') return L(this.lang, '链式代理', 'Relay');
    return type.length > 0 ? type : L(this.lang, '代理组', 'Group');
  }

  private groupCountLabel(group: GroupRow): string {
    if (group.members.length === group.totalCount) {
      return group.totalCount.toString() + ' ' + L(this.lang, '节点', 'nodes');
    }
    return group.members.length.toString() + ' / ' + group.totalCount.toString() + ' ' +
      L(this.lang, '节点', 'nodes');
  }

  private groupCurrentLine(group: GroupRow): string {
    if (group.now.length === 0) return L(this.lang, '未选择节点', 'No node selected');
    return L(this.lang, '当前：', 'Current: ') + group.now;
  }

  private nodeMeta(name: string): string {
    const info: Proxy | undefined = this.vm.proxies[name];
    if (info === undefined || info === null) return '';
    const bits: string[] = [];
    if (typeof info.type === 'string' && info.type.length > 0) bits.push(info.type);
    if (info.udp === true) bits.push('UDP');
    if (info.tfo === true) bits.push('TFO');
    return bits.join(' · ');
  }

  private isPendingSelect(groupName: string, nodeName: string): boolean {
    return this.pendingSelectGroup === groupName && this.pendingSelectNode === nodeName;
  }

  private canSelectNode(group: GroupRow, nodeName: string): boolean {
    if (!group.manual) return false;
    // A default selection can match the node without a saved GLOBAL choice.
    if (group.now === nodeName && !(group.name === 'GLOBAL' && this.vm.needsGlobalChoice())) return false;
    return this.canOperate();
  }

  private nodeNameColor(group: GroupRow, nodeName: string): string {
    if (group.now === nodeName) return this.p().accent;
    if (group.manual && !this.canOperate()) return this.p().muted;
    return this.p().text;
  }

  private isNodeTesting(groupName: string, nodeName: string): boolean {
    return this.testingKeys.includes(nodeName);
  }

  private isGroupTesting(groupName: string): boolean {
    return this.pendingGroupName === groupName || this.vmTestingGroup === groupName;
  }

  private canStartTest(): boolean {
    return this.canOperate();
  }

  private canTestNode(groupName: string, nodeName: string): boolean {
    return this.canStartTest() && this.vm.canProbe(nodeName);
  }

  private canTestGroup(group: GroupRow): boolean {
    const target = this.findVmGroup(group.name);
    return this.canStartTest() && target !== undefined && target.all.some((name: string): boolean => this.vm.canProbe(name));
  }

  // ===== 真实操作：换节点 / 模式 / 测速 =====

  private async selectNode(groupName: string, nodeName: string): Promise<void> {
    if (this.pendingSelectGroup.length > 0 || this.isAnyTestRunning() || this.modePending.length > 0) return;
    const group: GroupRow | undefined = this.findGroupRow(groupName);
    if (group === undefined || !this.canSelectNode(group, nodeName)) return;
    this.actionNotice = '';
    this.actionError = '';
    this.pendingSelectGroup = groupName;
    this.pendingSelectNode = nodeName;
    try {
      await this.vm.selectProxy(groupName, nodeName);
      this.syncViewState();
      this.actionNotice = groupName === 'GLOBAL' && this.vm.mode !== 'global'
        ? L(this.lang, '已选全局出口 ' + nodeName + '，点“全局”生效。', 'Selected ' + nodeName + '. Select Global to use this exit.')
        : L(this.lang, '已切换：' + groupName + ' → ' + nodeName, 'Switched: ' + groupName + ' → ' + nodeName);
    } catch (e) {
      this.actionError = L(this.lang, '切换节点失败：', 'Could not switch node: ') + displayError(e, this.lang);
      this.syncViewState();
    } finally {
      if (this.pendingSelectGroup === groupName && this.pendingSelectNode === nodeName) {
        this.pendingSelectGroup = '';
        this.pendingSelectNode = '';
      }
      this.syncViewState();
    }
  }

  private findGroupRow(name: string): GroupRow | undefined {
    const rows: GroupRow[] = this.visibleGroups();
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].name === name) return rows[i];
    }
    return undefined;
  }

  private async testNode(groupName: string, nodeName: string): Promise<void> {
    if (!this.canTestNode(groupName, nodeName)) return;
    this.actionNotice = '';
    this.actionError = '';
    this.pendingTestNode = nodeName;
    const epoch = this.refreshEpoch;
    const profile = this.vm.profileKey;
    try {
      const delay: number = await this.vm.testDelay(nodeName);
      if (!this.active || epoch !== this.refreshEpoch || profile !== this.vm.profileKey || this.isCoreBusy()) return;
      this.syncViewState();
      if (delay > 0) {
        this.actionNotice = L(this.lang,
          '测速完成：' + nodeName + ' · ' + delay.toString() + ' ms',
          'Test complete: ' + nodeName + ' · ' + delay.toString() + ' ms');
      } else {
        this.actionError = L(this.lang,
          delay === -1 ? nodeName + ' 测速超时。' : nodeName + ' 测速请求失败。',
          delay === -1 ? nodeName + ' timed out.' : nodeName + ' probe request failed.');
      }
    } catch (e) {
      this.actionError = L(this.lang, '节点测速失败：', 'Node test failed: ') + displayError(e, this.lang);
      this.syncViewState();
    } finally {
      if (this.pendingTestNode === nodeName) this.pendingTestNode = '';
      this.syncViewState();
    }
  }

  private async testGroup(group: GroupRow): Promise<void> {
    if (!this.canTestGroup(group)) return;
    const groupName: string = group.name;
    const target: ProxyGroup | undefined = this.findVmGroup(groupName);
    if (target === undefined) {
      this.actionError = L(this.lang, '该代理组已不在当前列表中，请刷新后重试。',
        'This proxy group is no longer in the current list. Refresh and try again.');
      return;
    }
    const names: string[] = this.groupMembers(target).filter((name: string): boolean => this.vm.canProbe(name));
    this.actionNotice = '';
    this.actionError = '';
    this.pendingGroupName = groupName;
    try {
      const results = await this.vm.testGroup(target);
      if (!this.active || this.disposed) return;
      this.syncViewState();
      let okCount: number = 0;
      let failedCount: number = 0;
      let timeoutCount: number = 0;
      let unfinishedCount: number = 0;
      for (let i = 0; i < names.length; i++) {
        const value = results[names[i]];
        if (typeof value !== 'number') unfinishedCount++;
        else if (value > 0) okCount++;
        else if (value === -1) timeoutCount++;
        else failedCount++;
      }
      if (okCount > 0) {
        let message: string = L(this.lang,
          '整组测速完成：' + okCount.toString() + ' 个节点返回了延迟',
          'Group test complete: ' + okCount.toString() + ' nodes returned a delay');
        if (failedCount + timeoutCount > 0) {
          message += L(this.lang,
            '，' + timeoutCount.toString() + ' 个超时，' + failedCount.toString() + ' 个请求失败。',
            '; ' + timeoutCount.toString() + ' timed out, ' + failedCount.toString() + ' request failures.');
        } else {
          message += L(this.lang, '。', '.');
        }
        this.actionNotice = message;
      } else if (failedCount + timeoutCount > 0) {
        this.actionError = L(this.lang,
          '整组测速无有效结果：' + timeoutCount.toString() + ' 个超时，' + failedCount.toString() + ' 个请求失败。',
          'No valid group results: ' + timeoutCount.toString() + ' timed out, ' + failedCount.toString() + ' request failures.');
      } else {
        this.actionError = L(this.lang,
          '整组测速结束，但没有可确认的有效延迟结果。',
          'The group test ended without any confirmable delay result.');
      }
      if (unfinishedCount > 0 && okCount > 0) {
        this.actionNotice += L(this.lang,
          ' 另有 ' + unfinishedCount.toString() + ' 个节点状态未确认。',
          ' ' + unfinishedCount.toString() + ' other nodes remain unconfirmed.');
      }
    } catch (e) {
      this.actionError = L(this.lang, '整组测速失败：', 'Group test failed: ') + displayError(e, this.lang);
      this.syncViewState();
    } finally {
      if (this.pendingGroupName === groupName) this.pendingGroupName = '';
      this.syncViewState();
    }
  }

  private canSwitchMode(target: string): boolean {
    if (!this.canOperate()) return false;
    return target !== this.modeView;
  }

  private requestMode(target: string): void {
    if (!this.canSwitchMode(target)) return;
    if (target === 'global' && this.vm.needsGlobalChoice()) {
      this.clearDisplayFilters();
      if (!this.isExpanded('GLOBAL')) this.toggleGroup('GLOBAL');
      this.actionError = '';
      this.actionNotice = L(this.lang, '请在 GLOBAL 组选择出口，再点“全局”。当前模式保持不变。',
        'Choose an exit in GLOBAL, then select Global. Your current mode stays active.');
      return;
    }
    const snap: DesktopCoreSnapshot = desktopCore.state();
    if (snap.phase === 'connected') {
      const p: DesktopPalette = this.p();
      const count: number = snap.connections;
      const message: string = count > 0
        ? L(this.lang,
          '当前桌面会话有 ' + count.toString() + ' 条活动连接。切换模式会让内核重新加载配置，现有连接可能短暂中断；本次操作不会主动断开桌面会话。',
          'The desktop session currently has ' + count.toString() +
            ' active connections. Changing the mode reloads the core configuration and may briefly interrupt them; this action does not disconnect the desktop session.')
        : L(this.lang,
          '桌面会话正在运行。切换模式会通过内核重新加载配置，现有连接可能短暂中断；本次操作不会主动断开桌面会话。',
          'The desktop session is running. Changing the mode reloads the core configuration and may briefly interrupt existing connections; this action does not disconnect the desktop session.');
      this.getUIContext().showAlertDialog({
        title: L(this.lang, '切换路由模式？', 'Switch routing mode?'),
        message: message,
        autoCancel: true,
        alignment: DialogAlignment.Center,
        primaryButton: {
          value: L(this.lang, '取消', 'Cancel'),
          fontColor: p.secondary,
          action: (): void => {}
        },
        secondaryButton: {
          value: L(this.lang, '切换模式', 'Switch mode'),
          fontColor: p.accent,
          action: (): void => {
            void this.applyMode(target);
          }
        }
      });
      return;
    }
    void this.applyMode(target);
  }

  private async applyMode(target: string): Promise<void> {
    if (!this.canSwitchMode(target)) return;
    this.actionNotice = '';
    this.actionError = '';
    this.modePending = target;
    try {
      await this.vm.setMode(target);
      this.syncViewState();
      if (this.vm.mode === target) {
        this.actionNotice = L(this.lang,
          '路由模式已切换为 ' + modeLabel(target, this.lang) + '。',
          'Routing mode switched to ' + modeLabel(target, this.lang) + '.');
      } else {
        this.actionError = L(this.lang,
          '内核尚未确认模式切换，当前模式保持不变。',
          'The core has not confirmed the mode change; the active mode is unchanged.');
      }
    } catch (e) {
      this.actionError = L(this.lang, '模式切换失败：', 'Mode switch failed: ') + displayError(e, this.lang);
      this.syncViewState();
    } finally {
      if (this.modePending === target) this.modePending = '';
      this.syncViewState();
    }
  }

  // ===== 延迟展示（真实数值 / 测速中 / 未知 / 超时 / 过期） =====

  private delayText(name: string): string {
    if (!this.vm.canProbe(name)) return L(this.lang, '不支持测速', 'Not measurable');
    const display: DelayDisplay = this.vm.delayDisplay(name, this.delayNow);
    if (display.state === 'fresh') {
      return display.value > 0 ? display.value.toString() + ' ms' :
        L(this.lang, '超时或失败', 'Timeout or failed');
    }
    if (display.state === 'stale') {
      return display.value > 0 ? display.value.toString() + ' ms · ' + L(this.lang, '已过期', 'stale') :
        L(this.lang, '旧结果无效', 'Invalid stale result');
    }
    if (display.state === 'timeout') return L(this.lang, '超时', 'Timeout');
    if (display.state === 'error') return L(this.lang, '请求失败', 'Request failed');
    if (display.state === 'testing') return L(this.lang, '测速中', 'Testing');
    return L(this.lang, '未测速', 'Not tested');
  }

  private delayForeground(name: string): string {
    const p: DesktopPalette = this.p();
    const display: DelayDisplay = this.vm.delayDisplay(name, this.delayNow);
    if (display.state === 'fresh' && display.value > 0) {
      if (display.value <= DELAY_GOOD_MS) return p.success;
      if (display.value <= DELAY_FAIR_MS) return p.warning;
      return p.danger;
    }
    if (display.state === 'timeout' || display.state === 'error') return p.danger;
    if (display.state === 'fresh' && display.value <= 0) return p.danger;
    return p.muted;
  }

  private delayBackground(name: string): string {
    const p: DesktopPalette = this.p();
    const display: DelayDisplay = this.vm.delayDisplay(name, this.delayNow);
    if (display.state === 'fresh' && display.value > 0) {
      if (display.value <= DELAY_GOOD_MS) return p.successSoft;
      if (display.value <= DELAY_FAIR_MS) return p.warningSoft;
      return p.dangerSoft;
    }
    if (display.state === 'timeout' || display.state === 'error') return p.dangerSoft;
    if (display.state === 'fresh' && display.value <= 0) return p.dangerSoft;
    return p.surfaceAlt;
  }

  private delayIcon(name: string): string {
    const display: DelayDisplay = this.vm.delayDisplay(name, this.delayNow);
    if (display.state === 'fresh' && display.value > 0) {
      if (display.value <= DELAY_GOOD_MS) return '✓';
      if (display.value <= DELAY_FAIR_MS) return '!';
      return '×';
    }
    if (display.state === 'timeout' || display.state === 'error' || (display.state === 'fresh' && display.value <= 0)) return '×';
    return '·';
  }

  private refreshInFlight(): boolean {
    return this.refreshingGroups || this.vmLoading;
  }

  private p(): DesktopPalette {
    return palette(this.dark);
  }

  private fs(base: number): number {
    return Math.round(base * this.fontScale);
  }

  private ctl(base: number): number {
    const ratio: number = this.fontScale > 1 ? this.fontScale : 1;
    return Math.round(base * ratio);
  }

  // ===== 视图：页首与反馈 =====

  @Builder
  private headerView() {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Text(L(this.lang, '代理', 'Proxies'))
          .fontSize(this.fs(25)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        Text(L(this.lang,
          '管理代理组与节点',
          'Manage proxy groups and nodes'))
          .fontSize(this.fs(13)).fontColor(this.p().secondary)
          .maxLines(this.compact ? 2 : 1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)

      Button({ type: ButtonType.Normal }) {
        Row({ space: 6 }) {
          if (this.refreshInFlight()) {
            LoadingProgress().width(this.ctl(14)).height(this.ctl(14)).color(this.p().accent)
          }
          Text(this.refreshInFlight() ? L(this.lang, '刷新中…', 'Refreshing…') :
            L(this.lang, '刷新列表', 'Refresh list'))
            .fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
            .fontColor(this.canRefreshGroups() || this.refreshInFlight() ? this.p().accent : this.p().muted)
            .maxLines(1)
        }.alignItems(VerticalAlign.Center)
      }
      .height(this.ctl(34)).padding({ left: 11, right: 11 }).borderRadius(8)
      .backgroundColor(this.p().surface)
      .border({ width: 1, color: this.p().border })
      .enabled(this.canRefreshGroups())
      .opacity(this.canRefreshGroups() || this.refreshInFlight() ? 1 : 0.55)
      .onClick(() => {
        if (this.canRefreshGroups()) void this.refreshGroups();
      })
    }.width('100%').alignItems(VerticalAlign.Center)
  }

  private dismissActionNotice(): void {
    this.actionNotice = '';
  }

  private dismissActionError(): void {
    this.actionError = '';
  }

  @Builder
  private feedbackArea() {
    if (this.actionNotice.length > 0) {
      Row({ space: 8 }) {
        Text('✓').fontSize(this.fs(12)).fontWeight(FontWeight.Bold).fontColor(this.p().success)
          .width(22).height(22).textAlign(TextAlign.Center).borderRadius(11)
          .backgroundColor(this.p().surface)
        Text(this.actionNotice).fontSize(this.fs(12)).fontColor(this.p().text)
          .layoutWeight(1).maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Button(L(this.lang, '关闭', 'Dismiss'), { type: ButtonType.Normal })
          .height(this.ctl(26)).fontSize(this.fs(11)).fontColor(this.p().secondary)
          .backgroundColor(Color.Transparent).padding({ left: 8, right: 8 })
          .onClick(() => { this.dismissActionNotice(); })
      }.width('100%').padding({ left: 10, right: 8, top: 8, bottom: 8 }).borderRadius(10)
      .backgroundColor(this.p().successSoft).alignItems(VerticalAlign.Center)
    }
    if (this.actionError.length > 0) {
      Row({ space: 8 }) {
        Text('!').fontSize(this.fs(12)).fontWeight(FontWeight.Bold).fontColor(this.p().danger)
          .width(22).height(22).textAlign(TextAlign.Center).borderRadius(11)
          .backgroundColor(this.p().surface)
        Text(this.actionError).fontSize(this.fs(12)).fontColor(this.p().danger)
          .layoutWeight(1).maxLines(4)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Button(L(this.lang, '关闭', 'Dismiss'), { type: ButtonType.Normal })
          .height(this.ctl(26)).fontSize(this.fs(11)).fontColor(this.p().danger)
          .backgroundColor(Color.Transparent).padding({ left: 8, right: 8 })
          .onClick(() => { this.dismissActionError(); })
      }.width('100%').padding({ left: 10, right: 8, top: 8, bottom: 8 }).borderRadius(10)
      .backgroundColor(this.p().dangerSoft).alignItems(VerticalAlign.Center)
    }
    if (this.groupsView.length > 0 && this.hasListError()) {
      Row({ space: 10 }) {
        Text('!').fontSize(this.fs(12)).fontWeight(FontWeight.Bold).fontColor(this.p().danger)
          .width(22).height(22).textAlign(TextAlign.Center).borderRadius(11)
          .backgroundColor(this.p().surface)
        Column({ space: 2 }) {
          Text(L(this.lang, '代理列表刷新失败，当前显示上次成功读取的数据',
            'Refreshing the proxy list failed; showing the last successful result'))
            .fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().danger)
          Text(this.primaryError()).fontSize(this.fs(11)).fontColor(this.p().secondary)
            .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Button(L(this.lang, '重试', 'Retry'), { type: ButtonType.Normal })
          .height(this.ctl(28)).fontSize(this.fs(11)).fontColor(this.p().danger)
          .backgroundColor(this.p().surface).padding({ left: 10, right: 10 }).borderRadius(7)
          .enabled(this.canRefreshGroups())
          .opacity(this.canRefreshGroups() ? 1 : 0.55)
          .onClick(() => {
            if (this.canRefreshGroups()) void this.refreshGroups();
          })
      }.width('100%').padding(10).borderRadius(10)
      .backgroundColor(this.p().dangerSoft).alignItems(VerticalAlign.Center)
    }
    if (this.groupsView.length > 0 && this.waitingForCore) {
      Row({ space: 8 }) {
        LoadingProgress().width(this.ctl(15)).height(this.ctl(15)).color(this.p().accent)
        Text(L(this.lang,
          '正在等待内核就绪；当前列表来自上次成功读取，操作暂不可用。',
          'Waiting for the core; this list is from the last successful read and actions are paused.'))
          .fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(1)
      }.width('100%').padding(10).borderRadius(10).backgroundColor(this.p().accentSoft)
      .alignItems(VerticalAlign.Center)
    }
  }

  // ===== 视图：左列搜索、筛选、组与节点 =====

  @Builder
  private mainContent() {
    Column({ space: 10 }) {
      if (this.groupsView.length > 0) {
        this.searchToolbar()
        Row({ space: 6 }) {
          Text(L(this.lang,
            '显示 ' + this.visibleGroups().length.toString() + ' / ' + this.groupsView.length.toString() +
              ' 组 · ' + this.visibleNodeCount().toString() + ' 个节点',
            'Showing ' + this.visibleGroups().length.toString() + ' / ' + this.groupsView.length.toString() +
              ' groups · ' + this.visibleNodeCount().toString() + ' nodes'))
            .fontSize(this.fs(11)).fontColor(this.p().muted).layoutWeight(1).maxLines(2)
          if (this.hasDisplayFilter()) {
            Button(L(this.lang, '清除筛选', 'Clear filters'), { type: ButtonType.Normal })
              .height(this.ctl(26)).fontSize(this.fs(11)).fontColor(this.p().accent)
              .backgroundColor(Color.Transparent).padding({ left: 8, right: 8 })
              .onClick(() => { this.clearDisplayFilters(); })
          }
        }.width('100%').alignItems(VerticalAlign.Center)
      }
      this.listBody()
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private searchToolbar() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        TextInput({ text: this.keyword, placeholder: L(this.lang, '搜索代理组或节点', 'Search groups or nodes') })
          .layoutWeight(1).height(this.ctl(36)).fontSize(this.fs(13))
          .fontColor(this.p().text).placeholderColor(this.p().muted)
          .backgroundColor(this.p().input).borderRadius(8)
          .border({ width: 1, color: this.p().border })
          .padding({ left: 10, right: 10 })
          .onChange((value: string) => { this.updateSearch(value); })
        if (this.keyword.length > 0) {
          Button(L(this.lang, '清除', 'Clear'), { type: ButtonType.Normal })
            .height(this.ctl(34)).fontSize(this.fs(12)).fontColor(this.p().secondary)
            .backgroundColor(this.p().surfaceAlt).padding({ left: 10, right: 10 }).borderRadius(8)
            .onClick(() => { this.updateSearch(''); })
        }
      }.width('100%').alignItems(VerticalAlign.Center)

      Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
        Text(L(this.lang, '分组', 'Group')).fontSize(this.fs(11)).fontColor(this.p().muted)
          .margin({ right: 6, bottom: 5 })
        this.filterChip(L(this.lang, '全部', 'All'), this.groupFilter === 'all', 'group', 'all')
        this.filterChip(L(this.lang, '手动选择', 'Manual'), this.groupFilter === 'manual', 'group', 'manual')
        this.filterChip(L(this.lang, '自动策略', 'Automatic'), this.groupFilter === 'auto', 'group', 'auto')
        Text(L(this.lang, '排序', 'Sort')).fontSize(this.fs(11)).fontColor(this.p().muted)
          .margin({ left: 6, right: 6, bottom: 5 })
        this.filterChip(L(this.lang, '默认', 'Default'), this.sortKey === 'default', 'sort', 'default')
        this.filterChip(L(this.lang, '延迟', 'Latency'), this.sortKey === 'latency', 'sort', 'latency')
        this.filterChip(L(this.lang, '名称', 'Name'), this.sortKey === 'name', 'sort', 'name')
        Text(L(this.lang, '节点', 'Nodes')).fontSize(this.fs(11)).fontColor(this.p().muted)
          .margin({ left: 6, right: 6, bottom: 5 })
        this.filterChip(L(this.lang, '全部', 'All'), this.nodeFilter === 'all', 'node', 'all')
        this.filterChip(L(this.lang, '可用', 'Available'), this.nodeFilter === 'alive', 'node', 'alive')
        this.filterChip(L(this.lang, '超时', 'Timeout'), this.nodeFilter === 'timeout', 'node', 'timeout')
      }.width('100%')
    }.width('100%').padding(10).backgroundColor(this.p().surface).borderRadius(10)
    .border({ width: 1, color: this.p().border }).alignItems(HorizontalAlign.Start)
  }

  @Builder
  private filterChip(label: string, selected: boolean, kind: string, value: string) {
    Button(label, { type: ButtonType.Normal })
      .height(this.ctl(27)).fontSize(this.fs(11))
      .fontWeight(selected ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(selected ? this.p().accent : this.p().secondary)
      .backgroundColor(selected ? this.p().accentSoft : this.p().surfaceAlt)
      .border({ width: 1, color: selected ? this.p().accent : this.p().border })
      .borderRadius(7).padding({ left: 8, right: 8 }).margin({ right: 5, bottom: 5 })
      .onClick(() => { this.setDisplayFilter(kind, value); })
  }

  @Builder
  private listBody() {
    if (this.groupsView.length > 0) {
      if (this.visibleGroups().length === 0) {
        this.noResultsState()
      } else {
        Column({ space: 8 }) {
          ForEach(this.visibleGroups(), (group: GroupRow) => {
            this.groupCard(group)
          }, (group: GroupRow) => this.groupRowKey(group))
        }.width('100%')
      }
    } else if (this.hasListError() && !this.refreshBusy()) {
      this.errorState(this.primaryError())
    } else if (this.refreshBusy() || this.waitingForCore || !this.viewReady) {
      this.loadingState(this.waitingForCore
        ? L(this.lang, '正在等待内核就绪，代理列表会在连接后载入。',
          'Waiting for the core; the proxy list will load once connected.')
        : L(this.lang, '正在读取当前配置与代理组…', 'Loading the current profile and proxy groups…'))
    } else if (!this.hasProfile) {
      this.unconfiguredState()
    } else {
      this.emptyGroupsState()
    }
  }

  @Builder
  private radioDot(selected: boolean, actionable: boolean) {
    Row().width(this.ctl(15)).height(this.ctl(15)).borderRadius(this.ctl(8))
      .backgroundColor(this.p().surface)
      .border({
        width: selected ? this.ctl(4) : 1,
        color: selected ? this.p().accent : (actionable ? this.p().borderStrong : this.p().border)
      })
  }

  @Builder
  private groupCard(group: GroupRow) {
    Column() {
      Row({ space: 8 }) {
        Row({ space: 8 }) {
          Text(this.isExpanded(group.name) ? '▾' : '▸')
            .fontSize(this.fs(12)).fontColor(this.p().muted).width(14).textAlign(TextAlign.Center)
          Column({ space: 2 }) {
            Row({ space: 6 }) {
              Text(group.name).fontSize(this.fs(14)).fontWeight(FontWeight.Medium)
                .fontColor(this.p().text).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
              Text(this.groupTypeLabel(group.type)).fontSize(this.fs(10)).fontWeight(FontWeight.Medium)
                .fontColor(group.manual ? this.p().accent : this.p().secondary)
                .backgroundColor(group.manual ? this.p().accentSoft : this.p().surface)
                .padding({ left: 6, right: 6, top: 2, bottom: 2 }).borderRadius(5).maxLines(1)
              Text(this.groupCountLabel(group)).fontSize(this.fs(10)).fontColor(this.p().muted).maxLines(1)
            }.width('100%').alignItems(VerticalAlign.Center)
            Text(this.groupCurrentLine(group)).fontSize(this.fs(11))
              .fontColor(group.now.length > 0 ? this.p().secondary : this.p().muted)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        }.layoutWeight(1).padding({ top: 8, bottom: 8, left: 4, right: 4 })
        .onClick(() => { this.toggleGroup(group.name); })

        if (this.visibleGroups().length > 0 && this.visibleGroups()[0].name === group.name) {
          Row({ space: 3 }) {
            ForEach(this.modeKeys, (mode: string) => { this.modeSegment(mode) }, (mode: string) => mode)
          }.padding(3).backgroundColor(this.p().input).borderRadius(9)
        }
        Button({ type: ButtonType.Normal }) {
          Row({ space: 5 }) {
            if (this.isGroupTesting(group.name)) {
              LoadingProgress().width(this.ctl(13)).height(this.ctl(13)).color(this.p().accent)
            }
            Text(this.isGroupTesting(group.name) ? L(this.lang, '测速中…', 'Testing…') :
              L(this.lang, '整组测速', 'Test group'))
              .fontSize(this.fs(11)).fontWeight(FontWeight.Medium)
              .fontColor(this.isGroupTesting(group.name) || this.canTestGroup(group) ? this.p().accent : this.p().muted)
              .maxLines(1)
          }.alignItems(VerticalAlign.Center)
        }
        .height(this.ctl(28)).padding({ left: 8, right: 8 }).borderRadius(7)
        .backgroundColor(this.p().surface)
        .border({ width: 1, color: this.p().border })
        .enabled(this.canTestGroup(group) && !this.isGroupTesting(group.name))
        .opacity(this.isGroupTesting(group.name) || this.canTestGroup(group) ? 1 : 0.5)
        .onClick(() => {
          if (!this.isGroupTesting(group.name)) void this.testGroup(group);
        })
      }.width('100%').padding({ left: 10, right: 10 }).backgroundColor(this.p().surface)
      .alignItems(VerticalAlign.Center)

      if (this.isExpanded(group.name)) {
        Divider().strokeWidth(1).color(this.p().border).width('100%')
        if (group.members.length === 0) {
          Text(L(this.lang, '当前筛选下没有可显示的节点。', 'No nodes are visible under the current filters.'))
            .fontSize(this.fs(12)).fontColor(this.p().muted)
            .width('100%').padding({ left: 14, right: 14, top: 12, bottom: 12 })
        } else {
          Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Start }) {
            ForEach(group.members, (nodeName: string) => {
              Column() { this.nodeRow(group, nodeName, true) }.width(this.compact ? '48%' : '24%')
                .margin({ right: this.compact ? 0 : '1%', bottom: 7 })
                .border({ width: 1, color: group.now === nodeName ? this.p().accent : this.p().border }).borderRadius(9).clip(true)
            }, (nodeName: string) => group.name + KEY_SEPARATOR + nodeName)
          }.width('100%').padding(9)
        }
      }
    }.width('100%').backgroundColor(this.p().surface).borderRadius(12)
    .border({ width: 1, color: this.p().border }).clip(true).alignItems(HorizontalAlign.Start)
  }

  @Builder
  private nodeRow(group: GroupRow, nodeName: string, first: boolean) {
    Column() {
      if (!first) {
        Divider().strokeWidth(1).color(this.p().border).width('100%').padding({ left: 12, right: 12 })
      }
      Column({ space: 4 }) {
        Button({ type: ButtonType.Normal }) {
          Row({ space: 8 }) {
            this.radioDot(group.now === nodeName, this.canSelectNode(group, nodeName))
            Column({ space: 1 }) {
              Text(nodeName).fontSize(this.fs(13))
                .fontWeight(group.now === nodeName ? FontWeight.Medium : FontWeight.Normal)
                .fontColor(this.nodeNameColor(group, nodeName))
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              if (this.nodeMeta(nodeName).length > 0) {
                Text(this.nodeMeta(nodeName)).fontSize(this.fs(10)).fontColor(this.p().muted)
                  .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          }.width('100%').alignItems(VerticalAlign.Center)
        }
        .width('100%').padding({ left: 2, right: 2, top: 4, bottom: 2 })
        .backgroundColor(Color.Transparent).borderRadius(6)
        .enabled(this.canSelectNode(group, nodeName))
        .onClick(() => {
          if (this.canSelectNode(group, nodeName)) void this.selectNode(group.name, nodeName);
        })

        Row({ space: 4 }) {
        if (this.isPendingSelect(group.name, nodeName)) {
          Row({ space: 5 }) {
            LoadingProgress().width(this.ctl(13)).height(this.ctl(13)).color(this.p().accent)
            Text(L(this.lang, '切换中…', 'Switching…')).fontSize(this.fs(11)).fontColor(this.p().accent).maxLines(1)
          }.padding({ left: 6, right: 6, top: 3, bottom: 3 }).borderRadius(6)
          .backgroundColor(this.p().accentSoft)
        } else if (this.isNodeTesting(group.name, nodeName)) {
          Row({ space: 5 }) {
            LoadingProgress().width(this.ctl(13)).height(this.ctl(13)).color(this.p().accent)
            Text(L(this.lang, '测速中', 'Testing')).fontSize(this.fs(11)).fontColor(this.p().accent).maxLines(1)
          }.padding({ left: 6, right: 6, top: 3, bottom: 3 }).borderRadius(6)
          .backgroundColor(this.p().accentSoft)
        } else {
          Row({ space: 3 }) {
            Text(this.delayIcon(nodeName)).fontSize(this.fs(11)).fontWeight(FontWeight.Bold)
              .fontColor(this.delayForeground(nodeName))
            Text(this.delayText(nodeName)).fontSize(this.fs(11)).fontWeight(FontWeight.Medium)
              .fontColor(this.delayForeground(nodeName)).maxLines(1)
          }.padding({ left: 6, right: 6, top: 3, bottom: 3 }).borderRadius(6)
          .backgroundColor(this.delayBackground(nodeName)).alignItems(VerticalAlign.Center)
        }

        Blank()
        Button({ type: ButtonType.Normal }) {
          Row({ space: 4 }) {
            if (this.isNodeTesting(group.name, nodeName)) {
              LoadingProgress().width(this.ctl(12)).height(this.ctl(12)).color(this.p().accent)
            }
            Text(this.isNodeTesting(group.name, nodeName) ? L(this.lang, '测速中', 'Testing') :
              L(this.lang, '测速', 'Test'))
              .fontSize(this.fs(11)).fontWeight(FontWeight.Medium)
              .fontColor(this.isNodeTesting(group.name, nodeName) || this.canTestNode(group.name, nodeName) ?
                this.p().accent : this.p().muted).maxLines(1)
          }.alignItems(VerticalAlign.Center)
        }
        .height(this.ctl(28)).padding({ left: 8, right: 8 }).borderRadius(7)
        .backgroundColor(this.p().surface)
        .border({ width: 1, color: this.p().border })
        .enabled(this.canTestNode(group.name, nodeName) && !this.isNodeTesting(group.name, nodeName))
        .opacity(this.isNodeTesting(group.name, nodeName) ? 1 : (this.canTestNode(group.name, nodeName) ? 1 : 0.5))
        .onClick(() => {
          if (!this.isNodeTesting(group.name, nodeName)) void this.testNode(group.name, nodeName);
        })
        }.width('100%').alignItems(VerticalAlign.Center)
      }.width('100%').padding({ left: 12, right: 10, top: 6, bottom: 6 })
      .alignItems(HorizontalAlign.Start)
      .backgroundColor(group.now === nodeName ? this.p().accentSoft : this.p().surface)
      .opacity(group.now === nodeName ? 0.96 : 1)
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  // ===== 视图：空 / 加载 / 错误 =====

  @Builder
  private loadingState(message: string) {
    Column({ space: 10 }) {
      LoadingProgress().width(26).height(26).color(this.p().accent)
      Text(message).fontSize(this.fs(13)).fontColor(this.p().secondary).textAlign(TextAlign.Center)
    }.width('100%').padding({ top: 28, bottom: 28, left: 16, right: 16 })
    .backgroundColor(this.p().surface).borderRadius(12).border({ width: 1, color: this.p().border })
    .alignItems(HorizontalAlign.Center).justifyContent(FlexAlign.Center)
  }

  @Builder
  private errorState(message: string) {
    Column({ space: 8 }) {
      Text(L(this.lang, '无法加载代理列表', 'Could not load the proxy list'))
        .fontSize(this.fs(15)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      Text(message).fontSize(this.fs(12)).fontColor(this.p().danger).textAlign(TextAlign.Center)
        .maxLines(6).textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(L(this.lang, '请确认内核和配置可用后重试。', 'Check that the core and a profile are available, then retry.'))
        .fontSize(this.fs(12)).fontColor(this.p().secondary).textAlign(TextAlign.Center)
      Button(L(this.lang, '重试', 'Retry'), { type: ButtonType.Normal })
        .height(this.ctl(32)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
        .fontColor(this.p().accent).backgroundColor(this.p().accentSoft)
        .padding({ left: 14, right: 14 }).borderRadius(8).margin({ top: 2 })
        .enabled(this.canRefreshGroups()).opacity(this.canRefreshGroups() ? 1 : 0.55)
        .onClick(() => { if (this.canRefreshGroups()) void this.refreshGroups(); })
    }.width('100%').padding({ top: 22, bottom: 22, left: 18, right: 18 })
    .backgroundColor(this.p().surface).borderRadius(12).border({ width: 1, color: this.p().border })
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private unconfiguredState() {
    Column({ space: 8 }) {
      Text(L(this.lang, '没有可用代理', 'No proxy profile configured'))
        .fontSize(this.fs(15)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      Text(L(this.lang,
        '请先在「配置」页导入订阅或创建本地配置，返回后即可在此选择代理组与节点。',
        'Import a subscription or create a local profile on the Profiles page, then return here to choose groups and nodes.'))
        .fontSize(this.fs(12)).fontColor(this.p().secondary).textAlign(TextAlign.Start)
      if (this.onNavigate !== undefined) {
        Button(L(this.lang, '前往配置', 'Open profiles'), { type: ButtonType.Normal })
          .height(this.ctl(32)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
          .fontColor(this.p().accent).backgroundColor(this.p().accentSoft)
          .padding({ left: 14, right: 14 }).borderRadius(8).margin({ top: 2 })
          .onClick(() => { this.goConfig(); })
      }
    }.width('100%').padding({ top: 18, bottom: 18, left: 18, right: 18 })
    .backgroundColor(this.p().surface).borderRadius(12).border({ width: 1, color: this.p().border })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private emptyGroupsState() {
    Column({ space: 8 }) {
      Text(L(this.lang, '当前配置没有可用的代理组', 'This profile has no proxy groups'))
        .fontSize(this.fs(15)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      Text(L(this.lang,
        '内核未返回代理组。该配置可能只包含直连规则或独立的代理节点。',
        'The core returned no proxy groups. This profile may contain only direct rules or standalone proxy nodes.'))
        .fontSize(this.fs(12)).fontColor(this.p().secondary).textAlign(TextAlign.Center)
      Button(L(this.lang, '重新读取', 'Reload'), { type: ButtonType.Normal })
        .height(this.ctl(32)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
        .fontColor(this.p().accent).backgroundColor(this.p().accentSoft)
        .padding({ left: 14, right: 14 }).borderRadius(8).margin({ top: 2 })
        .enabled(this.canRefreshGroups()).opacity(this.canRefreshGroups() ? 1 : 0.55)
        .onClick(() => { if (this.canRefreshGroups()) void this.refreshGroups(); })
    }.width('100%').padding({ top: 24, bottom: 24, left: 18, right: 18 })
    .backgroundColor(this.p().surface).borderRadius(12).border({ width: 1, color: this.p().border })
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private noResultsState() {
    Column({ space: 8 }) {
      Text(L(this.lang, '没有匹配的代理组或节点', 'No matching groups or nodes'))
        .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      Text(L(this.lang, '尝试更换关键词或放宽筛选条件。', 'Try another keyword or loosen the filters.'))
        .fontSize(this.fs(12)).fontColor(this.p().secondary).textAlign(TextAlign.Center)
      Button(L(this.lang, '清除搜索与筛选', 'Clear search and filters'), { type: ButtonType.Normal })
        .height(this.ctl(32)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
        .fontColor(this.p().accent).backgroundColor(this.p().accentSoft)
        .padding({ left: 14, right: 14 }).borderRadius(8).margin({ top: 2 })
        .onClick(() => { this.clearDisplayFilters(); })
    }.width('100%').padding({ top: 22, bottom: 22, left: 18, right: 18 })
    .backgroundColor(this.p().surface).borderRadius(12).border({ width: 1, color: this.p().border })
    .alignItems(HorizontalAlign.Center)
  }

  // ===== 视图：右栏路由模式 =====

  @Builder
  private modePanel() {
    Column({ space: 9 }) {
      Row({ space: 8 }) {
        Text(L(this.lang, '路由模式', 'Routing mode')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium)
          .fontColor(this.p().text).layoutWeight(1)
        Text(modeLabel(this.modeView, this.lang)).fontSize(this.fs(11)).fontWeight(FontWeight.Medium)
          .fontColor(this.p().accent).padding({ left: 7, right: 7, top: 2, bottom: 2 })
          .backgroundColor(this.p().accentSoft).borderRadius(6).maxLines(1)
      }.width('100%').alignItems(VerticalAlign.Center)
      Text(L(this.lang,
        '规则按配置分流，全局使用所选节点，直连不经过代理。',
        'Rule follows configured routing; Global uses the selected node; Direct bypasses proxies.'))
        .fontSize(this.fs(11)).fontColor(this.p().secondary).maxLines(3)
      Row({ space: 6 }) {
        ForEach(this.modeKeys, (mode: string) => {
          this.modeSegment(mode)
        }, (mode: string) => mode)
      }.width('100%').alignItems(VerticalAlign.Center)
      if (this.modePending.length > 0) {
        Row({ space: 6 }) {
          LoadingProgress().width(this.ctl(13)).height(this.ctl(13)).color(this.p().accent)
          Text(L(this.lang,
            '正在请求内核切换为 ' + modeLabel(this.modePending, this.lang) + '…',
            'Requesting ' + modeLabel(this.modePending, this.lang) + ' from the core…'))
            .fontSize(this.fs(11)).fontColor(this.p().accent).layoutWeight(1)
        }.width('100%').alignItems(VerticalAlign.Center)
      }
      if (this.corePhase === 'connected') {
        Row({ space: 6 }) {
          Row().width(6).height(6).borderRadius(3).backgroundColor(this.p().success)
          Text(this.coreConnections > 0
            ? L(this.lang, '桌面会话运行中 · ' + this.coreConnections.toString() + ' 条活跃连接',
              'Desktop session running · ' + this.coreConnections.toString() + ' active connections')
            : L(this.lang, '桌面会话运行中 · 当前无活跃连接', 'Desktop session running · no active connections'))
            .fontSize(this.fs(11)).fontColor(this.p().secondary).layoutWeight(1).maxLines(2)
        }.width('100%').alignItems(VerticalAlign.Center)
      } else if (this.corePhase === 'connecting' || this.corePhase === 'disconnecting') {
        Row({ space: 6 }) {
          LoadingProgress().width(this.ctl(12)).height(this.ctl(12)).color(this.p().muted)
          Text(this.corePhase === 'connecting'
            ? L(this.lang, '桌面会话正在连接，操作暂不可用。', 'Desktop session is connecting; actions are paused.')
            : L(this.lang, '桌面会话正在断开，操作暂不可用。', 'Desktop session is disconnecting; actions are paused.'))
            .fontSize(this.fs(11)).fontColor(this.p().secondary).layoutWeight(1).maxLines(2)
        }.width('100%').alignItems(VerticalAlign.Center)
      }
      Text(L(this.lang,
        '新模式只在真实 RPC 确认成功后显示；切换不会主动断开桌面会话。',
        'A new mode appears only after RPC confirms it. Switching never disconnects the desktop session here.'))
        .fontSize(this.fs(10)).fontColor(this.p().muted).maxLines(3)
    }.width('100%').padding(14).backgroundColor(this.p().surface).borderRadius(12)
    .border({ width: 1, color: this.p().border }).alignItems(HorizontalAlign.Start)
  }

  @Builder
  private modeSegment(mode: string) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 4 }) {
        if (this.modePending === mode) {
          LoadingProgress().width(this.ctl(12)).height(this.ctl(12)).color(this.p().accent)
        }
        Text(modeLabel(mode, this.lang)).fontSize(this.fs(12))
          .fontWeight(this.modeView === mode ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(this.modeView === mode || this.modePending === mode ? this.p().accent : this.p().secondary)
          .maxLines(1)
      }.alignItems(VerticalAlign.Center).justifyContent(FlexAlign.Center)
    }
    .height(this.ctl(30)).constraintSize({ minWidth: 48 }).padding({ left: 10, right: 10 }).borderRadius(6)
    .backgroundColor(this.modeView === mode ? this.p().surface : this.p().input)
    .border({
      width: 1,
      color: this.modeView === mode ? this.p().border : Color.Transparent
    })
    .enabled(this.canSwitchMode(mode))
    .opacity(this.modeView === mode || this.modePending === mode || this.canSwitchMode(mode) ? 1 : 0.55)
    .onClick(() => { this.requestMode(mode); })
  }

  // ===== 视图：右栏订阅资源（QueryProviders / 真实 UpdateProvider） =====

  @Builder
  private providersPanel() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Column({ space: 2 }) {
          Text(L(this.lang, '订阅资源', 'Subscription resources')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium)
            .fontColor(this.p().text)
          Text(L(this.lang, '内核返回的供应商及其可更新状态', 'Providers reported by the core and their update support'))
            .fontSize(this.fs(10)).fontColor(this.p().muted).maxLines(2)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Button({ type: ButtonType.Normal }) {
          Row({ space: 4 }) {
            if (this.providerLoading) {
              LoadingProgress().width(this.ctl(12)).height(this.ctl(12)).color(this.p().accent)
            }
            Text(this.providerLoading ? L(this.lang, '读取中…', 'Loading…') : L(this.lang, '刷新列表', 'Reload list'))
              .fontSize(this.fs(11)).fontWeight(FontWeight.Medium)
              .fontColor(this.canRefreshProviders() || this.providerLoading ? this.p().accent : this.p().muted)
              .maxLines(1)
          }.alignItems(VerticalAlign.Center)
        }
        .height(this.ctl(28)).padding({ left: 8, right: 8 }).borderRadius(7)
        .backgroundColor(this.p().surfaceAlt).border({ width: 1, color: this.p().border })
        .enabled(this.canRefreshProviders())
        .opacity(this.canRefreshProviders() || this.providerLoading ? 1 : 0.5)
        .onClick(() => {
          if (this.canRefreshProviders()) void this.loadProviders();
        })
      }.width('100%').alignItems(VerticalAlign.Center)

      if (this.providerLoading && this.providerViews.length === 0) {
        Row({ space: 8 }) {
          LoadingProgress().width(this.ctl(15)).height(this.ctl(15)).color(this.p().accent)
          Text(L(this.lang, '正在从内核读取资源列表…', 'Reading providers from the core…'))
            .fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(1)
        }.width('100%').padding({ top: 6, bottom: 6 }).alignItems(VerticalAlign.Center)
      } else if (this.providerError.length > 0) {
        Column({ space: 4 }) {
          Text(L(this.lang, '资源列表读取失败', 'Could not read providers'))
            .fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().danger)
          Text(this.providerError).fontSize(this.fs(11)).fontColor(this.p().danger).maxLines(5)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(L(this.lang, '可使用上方「刷新列表」重试。', 'Use “Reload list” above to retry.'))
            .fontSize(this.fs(11)).fontColor(this.p().secondary)
        }.width('100%').padding(9).borderRadius(8).backgroundColor(this.p().dangerSoft)
        .alignItems(HorizontalAlign.Start)
      } else if (!this.hasProfile) {
        Text(L(this.lang, '配置就绪后可读取内核返回的资源。', 'Providers reported by the core will appear once a profile is ready.'))
          .fontSize(this.fs(12)).fontColor(this.p().muted).maxLines(3)
      } else if (!this.providerLoaded && this.providerViews.length === 0) {
        Text(this.refreshBusy()
          ? L(this.lang, '代理列表就绪后读取资源…', 'Providers will load after the proxy list is ready…')
          : L(this.lang, '资源列表尚未读取，可使用「刷新列表」重试。', 'Providers have not been read yet. Use “Reload list” to retry.'))
          .fontSize(this.fs(12)).fontColor(this.p().muted).maxLines(3)
      } else if (this.providerViews.length === 0) {
        Text(L(this.lang,
          '内核返回了空的 Provider 列表。节点可能直接内联在配置中，因此这里没有可显示的订阅资源。',
          'The core returned no external providers. Nodes may be defined inline in the profile, so there are no subscription resources to list here.'))
          .fontSize(this.fs(12)).fontColor(this.p().secondary).maxLines(4)
      } else {
        Column({ space: 7 }) {
          ForEach(this.providerViews, (provider: ProviderView) => {
            this.providerRow(provider)
          }, (provider: ProviderView) => provider.name + KEY_SEPARATOR + provider.kind + KEY_SEPARATOR + provider.vehicle)
        }.width('100%')
      }

      if (this.providerLoaded && this.providerUpdatedAt > 0) {
        Text(L(this.lang, '列表读取于 ', 'List read at ') + formatTime(this.providerUpdatedAt, true))
          .fontSize(this.fs(10)).fontColor(this.p().muted).maxLines(2)
      }
    }.width('100%').padding(14).backgroundColor(this.p().surface).borderRadius(12)
    .border({ width: 1, color: this.p().border }).alignItems(HorizontalAlign.Start)
  }

  @Builder
  private providerRow(provider: ProviderView) {
    Column({ space: 5 }) {
      Row({ space: 6 }) {
        Text(provider.name).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
        Text(this.providerKindLabel(provider.kind)).fontSize(this.fs(10)).fontWeight(FontWeight.Medium)
          .fontColor(provider.kind.toLowerCase() === 'proxy' ? this.p().accent : this.p().secondary)
          .backgroundColor(provider.kind.toLowerCase() === 'proxy' ? this.p().accentSoft : this.p().surface)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 }).borderRadius(5).maxLines(1)
        Text(this.providerVehicleLabel(provider.vehicle)).fontSize(this.fs(10)).fontColor(this.p().secondary)
          .backgroundColor(this.p().surface).padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .borderRadius(5).maxLines(1)
      }.width('100%').alignItems(VerticalAlign.Center)
      Text(L(this.lang, '节点：', 'Nodes: ') + provider.nodeCountText)
        .fontSize(this.fs(11)).fontColor(this.p().secondary).maxLines(2)
      Text(L(this.lang, '更新时间：', 'Updated: ') + provider.updatedText)
        .fontSize(this.fs(11)).fontColor(this.p().secondary).maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(L(this.lang, '流量：', 'Traffic: ') + provider.trafficText)
        .fontSize(this.fs(11)).fontColor(this.p().secondary).maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      if (this.providerCanUpdate(provider)) {
        Row({ space: 6 }) {
          Text(this.updatingProvider === provider.name
            ? L(this.lang, '由内核同步更新资源并回读节点…', 'The core is updating the resource and reloading nodes…')
            : (provider.vehicle.toUpperCase() === 'HTTP'
              ? L(this.lang, '由内核重新拉取远程订阅', 'Kernel re-fetches this remote subscription')
              : L(this.lang, '由内核重新读取本地资源文件', 'Kernel re-reads this local provider file')))
            .fontSize(this.fs(10)).fontColor(this.updatingProvider === provider.name ? this.p().accent : this.p().muted)
            .layoutWeight(1).maxLines(3)
          Button({ type: ButtonType.Normal }) {
            Row({ space: 4 }) {
              if (this.updatingProvider === provider.name) {
                LoadingProgress().width(this.ctl(12)).height(this.ctl(12)).color(this.p().accent)
              }
              Text(this.updatingProvider === provider.name
                ? L(this.lang, '更新中…', 'Updating…')
                : L(this.lang, '更新资源', 'Update'))
                .fontSize(this.fs(10)).fontWeight(FontWeight.Medium)
                .fontColor(this.updatingProvider === provider.name || this.canUpdateProvider(provider) ?
                  this.p().accent : this.p().muted).maxLines(1)
            }.alignItems(VerticalAlign.Center)
          }
          .height(this.ctl(28)).padding({ left: 9, right: 9 }).borderRadius(7)
          .backgroundColor(this.p().surface)
          .border({ width: 1, color: this.updatingProvider === provider.name ? this.p().accent : this.p().border })
          .enabled(this.canUpdateProvider(provider))
          .opacity(this.updatingProvider === provider.name || this.canUpdateProvider(provider) ? 1 : 0.5)
          .onClick(() => {
            if (this.canUpdateProvider(provider)) void this.updateProviderResource(provider);
          })
        }.width('100%').alignItems(VerticalAlign.Center)
      } else {
        Text(this.providerUpdateHint(provider)).fontSize(this.fs(10)).fontColor(this.p().muted)
          .width('100%').padding({ top: 3, bottom: 1 }).maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
    }.width('100%').padding(9).backgroundColor(this.p().surfaceAlt).borderRadius(8)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder private egressSummary() {
    Column({ space: 8 }) {
      Row() {
        Text(L(this.lang, '当前出口', 'Current egress')).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        Blank()
        Text(this.currentEgress === MULTIPLE_ACTIVE_EGRESSES ? L(this.lang, '多个出口 / 含未归因连接', 'Multiple / partly unattributed') : this.currentEgress.length > 0 ? this.currentEgress : L(this.lang, '尚无活动连接证据', 'No active-flow evidence'))
          .fontSize(this.fs(12)).fontColor(this.p().accent).padding(6).backgroundColor(this.p().accentSoft).borderRadius(12)
      }.width('100%')
      Text(L(this.lang, '仅汇总当前活动连接的实际叶子出口；多出口或部分未知会单独标明，不以所选策略组推测。', 'Summarizes actual leaf exits of active flows; multiple or partly unknown exits are explicit, never inferred from a selected group.'))
        .fontSize(this.fs(12)).fontColor(this.p().secondary)
    }.width('100%').padding(17).backgroundColor(this.p().surface).borderRadius(12).border({ width: 1, color: this.p().border }).alignItems(HorizontalAlign.Start)
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        this.headerView()
        this.feedbackArea()
        if (this.hasProfile && this.visibleGroups().length === 0) this.modePanel()
        this.mainContent()
        if (this.hasProfile) {
          this.egressSummary()
          this.providersPanel()
        }
      }
      .width('100%').constraintSize({ maxWidth: 1680 })
      .padding({
        left: this.compact ? 18 : 26,
        right: this.compact ? 18 : 26,
        top: this.compact ? 18 : 22,
        bottom: 24
      })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%').height('100%').align(Alignment.Top).backgroundColor(this.p().bg)
    .scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring)
  }
}
