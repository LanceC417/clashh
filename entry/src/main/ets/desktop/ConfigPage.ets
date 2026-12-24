import { common } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { Profile, ProfileType } from 'proxy_core';
import { showClashDialog } from '../common/ClashPopup';
import { ProfilePresentationData, ProfileRepository } from '../service/ProfileRepository';
import { inspectSubscriptionUrl, parseConfigContentAsync } from '../service/ProfileInput';
import { ShareLinkConvertError } from '../service/ShareLinkParser';
import { canAutomaticallyCheck, sortProfilesForPresentation } from '../service/SubscriptionPresentation';
import { buildDesktopRule, DESKTOP_RULE_TYPES, moveDesktopRule, parseDesktopEditableRule, replaceDesktopRule, splitDesktopRules } from '../utils/DesktopRuleEditor';
import { DesktopConfigDraftStore } from './DesktopConfigDraft';
import { previewDesktopProfile, queryDesktopAppliedProfile } from '../service/CoreSession';
import { desktopConfigDiff, redactDesktopConfig } from '../utils/DesktopConfigPreview';
import { DesktopCoreSnapshot, desktopCore } from './DesktopCoreService';
import { DesktopPalette, displayError, errorReason, errorText, formatBytes, formatDateTime, L, palette } from './DesktopKit';

const SAMPLE_LIMIT: number = 12;
const TOP_KEY_LIMIT: number = 24;

interface FeedbackState { kind: string; text: string; }
interface RuleRow { index: number; text: string; }
interface ProxyRow { index: number; name: string; kind: string; }
interface GroupRow { index: number; name: string; kind: string; members: number; }
interface OverrideRow { key: string; group: string; node: string; }

function isMapping(value: Object | undefined): boolean {
  return value !== undefined && value !== null && typeof value === 'object' && !Array.isArray(value);
}

function objectField(value: Object | undefined, key: string): Object | undefined {
  if (!isMapping(value)) return undefined;
  const map: Record<string, Object | undefined> = value as Record<string, Object | undefined>;
  return map[key];
}

@Component
export struct ConfigPage {
  @Prop lang: string = 'zh';
  @Prop dark: boolean = false;
  @Prop fontScale: number = 1.0;
  @Prop compact: boolean = false;
  @Prop @Watch('onActiveChanged') active: boolean = true;
  // 不从父组件经 @Prop 传递原生 Context（对象会被观测包装，filesDir 等原生 getter 不可靠）；各页自行取宿主 UIAbility 上下文。
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  @StorageProp('ClashH.profileChangeEpoch') @Watch('onRepositoryChanged') private profileChangeEpoch: number = 0;
  @State private previewReveal: boolean = false;
  @State private importPane: string = '';
  @State private inspectorTab: string = 'source';
  @State private previewText: string = '';
  @State private previewUid: string = '';
  @State private previewKind: string = '';
  @State private previewBusy: boolean = false;
  private previewEpoch: number = 0;
  @State profiles: Profile[] = [];
  @State currentUid: string = '';
  @State rescueUids: string[] = [];
  @State cleanupUids: string[] = [];
  @State selectedUid: string = '';
  @State loaded: boolean = false;
  @State loading: boolean = true;
  @State refreshing: boolean = false;
  @State loadError: string = '';
  @State indexWarning: string = '';
  @State feedback: FeedbackState = { kind: '', text: '' };
  @State busy: string = '';
  @State busyUid: string = '';

  @State coreSnap: DesktopCoreSnapshot = desktopCore.state();
  @State urlInput: string = '';
  @State shareInput: string = '';

  @State editingUid: string = '';
  @State editingName: string = '';
  @State editingDesc: string = '';
  @State editingUrl: string = '';
  @State editError: string = '';

  @State ruleUid: string = '';
  @State rulePhase: string = 'idle';
  @State ruleError: string = '';
  @State ruleRows: RuleRow[] = [];
  @State proxyRows: ProxyRow[] = [];
  @State groupRows: GroupRow[] = [];
  @State ruleCount: number = 0;
  @State proxyCount: number = 0;
  @State groupCount: number = 0;
  @State rulesPresent: boolean = false;
  @State proxiesPresent: boolean = false;
  @State groupsPresent: boolean = false;
  @State rulesIsArray: boolean = false;
  @State proxiesIsArray: boolean = false;
  @State groupsIsArray: boolean = false;
  @State topKeys: string[] = [];
  @State topKeyCount: number = 0;

  private pageAlive: boolean = false;
  private repositoryInstance: ProfileRepository | null = null;
  private refreshEpoch: number = 0;
  private ruleEpoch: number = 0;
  private coreListener: (state: DesktopCoreSnapshot) => void = (state: DesktopCoreSnapshot): void => {
    this.coreSnap = state;
  };

  aboutToAppear(): void {
    this.context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.pageAlive = true;
    desktopCore.subscribe(this.coreListener);
    void this.refreshStore(true);
  }

  aboutToDisappear(): void {
    this.pageAlive = false;
    desktopCore.unsubscribe(this.coreListener);
    this.refreshEpoch += 1;
    this.ruleEpoch += 1;
    this.clearPreview();
  }

  private onRepositoryChanged(): void {
    // Refresh metadata without replacing the independent source/rule editor state.
    if (this.active && this.pageAlive && this.loaded && this.busy.length === 0) void this.refreshStore(false);
  }

  private onActiveChanged(): void {
    if (this.active && this.pageAlive && this.loaded && this.busy.length === 0) void this.refreshStore(false);
  }

  private p(): DesktopPalette { return palette(this.dark); }
  private fs(base: number): number { return Math.round(base * this.fontScale); }
  private repo(): ProfileRepository {
    if (this.repositoryInstance === null) this.repositoryInstance = new ProfileRepository(this.context);
    return this.repositoryInstance;
  }

  private notify(kind: string, text: string): void {
    const next: FeedbackState = { kind: kind, text: text };
    this.feedback = next;
  }

  private beginBusy(kind: string, uid: string): void {
    this.busy = kind;
    this.busyUid = uid;
    this.notify('', '');
  }

  private endBusy(): void { this.busy = ''; this.busyUid = ''; }
  private canOperate(): boolean { return this.active && this.busy.length === 0 && this.editingUid.length === 0; }
  private canSaveEdit(): boolean { return this.active && this.busy.length === 0; }

  private sortedProfiles(): Profile[] { return sortProfilesForPresentation(this.profiles, this.currentUid); }
  private findProfile(uid: string): Profile | undefined {
    return this.profiles.find((item: Profile): boolean => item.uid === uid);
  }
  private selectedProfile(): Profile | undefined { return this.findProfile(this.selectedUid); }
  private currentName(): string {
    const current = this.findProfile(this.currentUid);
    return current === undefined ? '' : current.name;
  }
  private hasUid(list: string[], uid: string): boolean { return list.indexOf(uid) >= 0; }
  private isPinned(profile: Profile): boolean { return (profile.pinnedAt ?? 0) > 0; }
  private isRemote(profile: Profile): boolean { return profile.type === ProfileType.Remote; }

  private coreUses(uid: string): boolean {
    return uid.length > 0 && this.coreSnap.profileId === uid && this.coreSnap.phase !== 'disconnected';
  }

  private clearRuleData(): void {
    this.ruleRows = [];
    this.proxyRows = [];
    this.groupRows = [];
    this.ruleCount = 0;
    this.proxyCount = 0;
    this.groupCount = 0;
    this.rulesPresent = false;
    this.proxiesPresent = false;
    this.groupsPresent = false;
    this.rulesIsArray = false;
    this.proxiesIsArray = false;
    this.groupsIsArray = false;
    this.topKeys = [];
    this.topKeyCount = 0;
  }

  private async refreshStore(initial: boolean): Promise<void> {
    const token: number = ++this.refreshEpoch;
    this.loadError = '';
    if (initial || !this.loaded) this.loading = true;
    else this.refreshing = true;
    try {
      const presentation: ProfilePresentationData = await this.repo().listForPresentation();
      if (!this.pageAlive || token !== this.refreshEpoch) return;
      this.profiles = presentation.store.profiles.slice();
      this.currentUid = presentation.store.current;
      this.rescueUids = presentation.rescueUids.slice();
      this.cleanupUids = presentation.cleanupUids.slice();
      const warning: string = this.repo().takeIndexWarning();
      if (warning.length > 0) this.indexWarning = warning;
      if (this.editingUid.length > 0 && this.findProfile(this.editingUid) === undefined) {
        this.editingUid = '';
        this.editingName = '';
        this.editingDesc = '';
        this.editingUrl = '';
        this.editError = '';
      }
      let next: string = this.selectedUid;
      if (next.length === 0 || this.findProfile(next) === undefined) {
        if (this.currentUid.length > 0 && this.findProfile(this.currentUid) !== undefined) next = this.currentUid;
        else if (this.profiles.length > 0) next = this.profiles[0].uid;
        else next = '';
      }
      this.selectedUid = next;
      this.updateSelectedOverrideSummary();
      this.loaded = true;
      if (next.length > 0) void this.loadRulesFor(next);
      else {
        this.ruleEpoch += 1;
        this.ruleUid = '';
        this.rulePhase = 'idle';
        this.ruleError = '';
        this.clearRuleData();
      }
    } catch (error) {
      if (token === this.refreshEpoch && this.pageAlive) {
        this.loadError = displayError(error, this.lang);
        if (!this.loaded) {
          this.profiles = [];
          this.currentUid = '';
          this.rescueUids = [];
          this.cleanupUids = [];
          this.selectedUid = '';
        }
      }
    } finally {
      if (token === this.refreshEpoch) { this.refreshing = false; this.loading = false; }
    }
  }

  private async loadRulesFor(uid: string): Promise<void> {
    this.clearPreview();
    const token: number = ++this.ruleEpoch;
    this.ruleUid = uid;
    this.ruleError = '';
    this.clearRuleData();
    if (uid.length === 0) { this.rulePhase = 'idle'; return; }
    this.rulePhase = 'loading';
    try {
      const body: string = await fileIo.readText(`${this.context.filesDir}/profiles/${uid}.yaml`);
      if (token !== this.ruleEpoch || !this.pageAlive) return;
      const root: Record<string, Object | undefined> = await parseConfigContentAsync(body);
      if (token !== this.ruleEpoch || !this.pageAlive) return;
      this.applyRuleRoot(root);
      this.rulePhase = 'ready';
    } catch (error) {
      if (token === this.ruleEpoch && this.pageAlive) {
        this.ruleError = displayError(error, this.lang);
        this.rulePhase = 'error';
      }
    }
  }

  private applyRuleRoot(root: Record<string, Object | undefined>): void {
    const keys: string[] = Object.keys(root).sort();
    this.topKeys = keys;
    this.topKeyCount = keys.length;
    const rulesValue: Object | undefined = root['rules'];
    this.rulesPresent = rulesValue !== undefined && rulesValue !== null;
    this.rulesIsArray = this.rulesPresent && Array.isArray(rulesValue);
    const ruleList: RuleRow[] = [];
    if (this.rulesIsArray) {
      const source: Object[] = rulesValue as Object[];
      this.ruleCount = source.length;
      for (let i = 0; i < source.length && ruleList.length < SAMPLE_LIMIT; i += 1) {
        const item: Object = source[i];
        let shown: string = L(this.lang, '（非文本规则条目）', '(non-text rule entry)');
        if (typeof item === 'string' || typeof item === 'number' || typeof item === 'boolean') shown = String(item);
        ruleList.push({ index: i + 1, text: shown });
      }
    } else this.ruleCount = 0;
    this.ruleRows = ruleList;

    const proxiesValue: Object | undefined = root['proxies'];
    this.proxiesPresent = proxiesValue !== undefined && proxiesValue !== null;
    this.proxiesIsArray = this.proxiesPresent && Array.isArray(proxiesValue);
    const proxyList: ProxyRow[] = [];
    if (this.proxiesIsArray) {
      const source: Object[] = proxiesValue as Object[];
      this.proxyCount = source.length;
      for (let i = 0; i < source.length && proxyList.length < SAMPLE_LIMIT; i += 1) {
        const item: Object = source[i];
        const rawName: Object | undefined = objectField(item, 'name');
        const rawType: Object | undefined = objectField(item, 'type');
        const name: string = typeof rawName === 'string' && (rawName as string).trim().length > 0 ? rawName as string : L(this.lang, `未命名节点 #${i + 1}`, `Unnamed proxy #${i + 1}`);
        const kind: string = typeof rawType === 'string' && (rawType as string).trim().length > 0 ? rawType as string : L(this.lang, '类型未知', 'type unknown');
        proxyList.push({ index: i + 1, name: name, kind: kind });
      }
    } else this.proxyCount = 0;
    this.proxyRows = proxyList;

    const groupsValue: Object | undefined = root['proxy-groups'];
    this.groupsPresent = groupsValue !== undefined && groupsValue !== null;
    this.groupsIsArray = this.groupsPresent && Array.isArray(groupsValue);
    const groupList: GroupRow[] = [];
    if (this.groupsIsArray) {
      const source: Object[] = groupsValue as Object[];
      this.groupCount = source.length;
      for (let i = 0; i < source.length && groupList.length < SAMPLE_LIMIT; i += 1) {
        const item: Object = source[i];
        const rawName: Object | undefined = objectField(item, 'name');
        const rawType: Object | undefined = objectField(item, 'type');
        const membersValue: Object | undefined = objectField(item, 'proxies');
        const members: number = Array.isArray(membersValue) ? (membersValue as Object[]).length : -1;
        const name: string = typeof rawName === 'string' && (rawName as string).trim().length > 0 ? rawName as string : L(this.lang, `未命名策略组 #${i + 1}`, `Unnamed group #${i + 1}`);
        const kind: string = typeof rawType === 'string' && (rawType as string).trim().length > 0 ? rawType as string : L(this.lang, '类型未知', 'type unknown');
        groupList.push({ index: i + 1, name: name, kind: kind, members: members });
      }
    } else this.groupCount = 0;
    this.groupRows = groupList;
  }

  private async retryLoad(): Promise<void> {
    if (this.busy.length > 0) return;
    this.busy = 'refresh';
    this.busyUid = '';
    this.notify('', '');
    await this.refreshStore(!this.loaded);
    if (this.loadError.length === 0) this.notify('success', L(this.lang, '配置列表已从仓库重新读取。', 'Profile list reloaded from the repository.'));
    this.endBusy();
  }

  private async manualRefresh(): Promise<void> {
    if (!this.canOperate()) return;
    this.beginBusy('refresh', '');
    await this.refreshStore(false);
    if (this.loadError.length === 0) this.notify('success', L(this.lang, '已刷新配置列表，并重新读取所选配置的 YAML 摘要。', 'Profiles refreshed and the selected YAML summary was reread.'));
    this.endBusy();
  }

  private chooseProfile(uid: string): void {
    this.clearPreview();
    this.previewReveal = false;
    this.selectedUid = uid;
    this.updateSelectedOverrideSummary();
    void this.loadRulesFor(uid);
  }

  private selectProfile(uid: string): void {
    if ((this.editingUid.length > 0 || this.draftSourceUid.length > 0 || this.ruleDraftUid.length > 0 || this.parameterUid.length > 0) && uid !== this.selectedUid) {
      this.notify('info', L(this.lang, '正在编辑配置信息，请先保存或取消后再切换条目。', 'Finish or cancel the current edit before selecting another profile.'));
      return;
    }
    if (uid === this.selectedUid) return;
    this.feedback = { kind: '', text: '' };
    this.chooseProfile(uid);
  }

  private confirmAction(title: string, message: string, confirmLabel: string, danger: boolean): Promise<boolean> {
    return new Promise<boolean>((resolve: (value: boolean) => void): void => {
      try {
        showClashDialog(this.getUIContext(), {
          title: title,
          message: message,
          buttons: [
            { text: confirmLabel, color: danger ? this.p().danger : this.p().accent },
            { text: L(this.lang, '取消', 'Cancel'), color: this.p().secondary }
          ]
        }).then((): void => { resolve(true); }).catch((): void => { resolve(false); });
      } catch (_dialogError) { resolve(false); }
    });
  }

  private httpRisk(host: string, action: string): string {
    return L(this.lang,
      `${action}将使用明文 HTTP 连接 ${host}。订阅内容与节点凭据可能被窃听或篡改，请仅在信任网络并确认地址来源时继续。`,
      `${action} will use plain HTTP to ${host}. Subscription content and proxy credentials may be intercepted or modified. Continue only on a trusted network and if you trust this address.`);
  }

  @State private ruleDraftUid: string = '';
  @State private ruleDraftText: string = '';
  @State private ruleFilter: string = '';
  @State private ruleFormType: string = 'DOMAIN-SUFFIX';
  @State private ruleFormValue: string = '';
  @State private ruleFormTarget: string = 'DIRECT';
  @State private ruleFormIndex: number = -1;
  @State private ruleTargets: string[] = ['DIRECT', 'REJECT', 'REJECT-DROP', 'PASS'];
  private draftStore(): DesktopConfigDraftStore { return new DesktopConfigDraftStore(this.context); }
  private draftKey(): string { return this.draftSourceUid.length > 0 ? 'source-' + this.draftSourceUid : 'new'; }

  private visibleRuleDraftRows(): RuleRow[] {
    const filter = this.ruleFilter.trim().toLowerCase();
    const rows: RuleRow[] = [];
    const lines = splitDesktopRules(this.ruleDraftText);
    for (let i = 0; i < lines.length && rows.length < 100; i++) {
      if (filter.length === 0 || lines[i].toLowerCase().includes(filter)) rows.push({ index: i, text: lines[i] });
    }
    return rows;
  }
  private ruleTypeOptions(): SelectOption[] { return DESKTOP_RULE_TYPES.map((value: string): SelectOption => ({ value: value })); }
  private ruleTargetOptions(): SelectOption[] { return this.ruleTargets.map((value: string): SelectOption => ({ value: value })); }
  private resetRuleForm(): void { this.ruleFormIndex = -1; this.ruleFormValue = ''; this.ruleFormType = 'DOMAIN-SUFFIX'; this.ruleFormTarget = 'DIRECT'; }
  private editStructuredRule(row: RuleRow): void {
    const parsed = parseDesktopEditableRule(row.text);
    if (!parsed) { this.notify('info', L(this.lang, '该高级规则请在下方文本编辑器修改。', 'Edit this advanced rule in the text editor below.')); return; }
    this.ruleFormType = parsed.type; this.ruleFormValue = parsed.value; this.ruleFormTarget = parsed.target; this.ruleFormIndex = row.index;
  }
  private saveStructuredRule(): void {
    try {
      const rule = buildDesktopRule(this.ruleFormType, this.ruleFormValue, this.ruleFormTarget, this.ruleTargets);
      this.ruleDraftText = replaceDesktopRule(splitDesktopRules(this.ruleDraftText), this.ruleFormIndex, rule).join('\n');
      this.resetRuleForm();
    } catch (error) { this.notify('error', L(this.lang, '规则未添加：检查匹配值、现有策略、重复项或 2000 条限制。', 'Rule unchanged: check value, existing policy, duplicate rule or 2,000-rule limit.') + errorReason(error, this.lang)); }
  }
  private moveRule(row: RuleRow, delta: number): void {
    try { this.ruleDraftText = moveDesktopRule(splitDesktopRules(this.ruleDraftText), row.index, delta).join('\n'); this.resetRuleForm(); }
    catch (_) { /* boundary buttons are disabled */ }
  }
  private removeRule(row: RuleRow): void {
    const lines = splitDesktopRules(this.ruleDraftText); lines.splice(row.index, 1); this.ruleDraftText = lines.join('\n'); this.resetRuleForm();
  }
  private async saveRuleDraft(): Promise<void> {
    if (!this.canOperate() || this.ruleDraftUid.length === 0) return;
    this.beginBusy('rule-draft-save', this.ruleDraftUid);
    try {
      await this.draftStore().write('rules-' + this.ruleDraftUid, { schema: 1, uid: this.ruleDraftUid, name: '', body: this.ruleDraftText, baseline: '', savedAt: Date.now() });
      this.ruleSavedText = this.ruleDraftText;
      this.notify('success', L(this.lang, '规则草稿已保存到本机，重开编辑时恢复；尚未应用。', 'Rule draft saved locally and restored when reopened; not applied.'));
    } catch (error) { this.notify('error', L(this.lang, '规则草稿保存失败，编辑内容仍保留。', 'Rule draft could not be saved; editor text is retained.') + errorReason(error, this.lang)); }
    finally { this.endBusy(); }
  }


  private async openRuleDraft(): Promise<void> {
    if (!this.canOperate()) return;
    const profile = this.selectedProfile();
    if (profile === undefined) return;
    this.beginBusy('rules-edit', profile.uid);
    try {
      const source = await fileIo.readText(this.context.filesDir + '/profiles/' + profile.uid + '.yaml');
      const raw = await parseConfigContentAsync(source);
      const original = raw['rules'];
      const rules = profile.desktopRuleOverride ?? (Array.isArray(original) ? original as string[] : []);
      const saved = await this.draftStore().read('rules-' + profile.uid);
      this.ruleDraftText = saved !== undefined ? saved.body : rules.join('\n');
      this.ruleDraftUid = profile.uid; this.ruleSavedText = this.ruleDraftText;
      const targets: string[] = ['DIRECT', 'REJECT', 'REJECT-DROP', 'PASS'];
      for (const section of ['proxies', 'proxy-groups']) {
        const entries = raw[section];
        if (Array.isArray(entries)) for (const entry of entries as Record<string, Object | undefined>[]) {
          const name = entry['name']; if (typeof name === 'string' && targets.indexOf(name) < 0) targets.push(name);
        }
      }
      this.ruleTargets = targets; this.ruleFilter = ''; this.resetRuleForm();
      if (saved !== undefined) this.notify('info', L(this.lang, '已恢复本机保存的规则草稿，尚未应用。', 'Saved local rule draft restored; not applied.'));
    } catch (error) { this.notify('error', L(this.lang, '规则读取失败。', 'Could not read rules.') + errorReason(error, this.lang)); }
    finally { this.endBusy(); }
  }

  private cancelRuleDraft(): void {
    this.ruleDraftUid = '';
    this.ruleDraftText = '';
  }

  private async applyRuleDraft(inherit: boolean): Promise<void> {
    if (!this.canOperate() || this.ruleDraftUid !== this.selectedUid) return;
    const uid = this.ruleDraftUid;
    const rules: string[] | undefined = inherit ? undefined : splitDesktopRules(this.ruleDraftText);
    const confirmed = await this.confirmAction(
      inherit ? L(this.lang, '恢复原始规则？', 'Inherit source rules?') : L(this.lang, '校验并应用独立规则？', 'Validate and apply rule override?'),
      L(this.lang, '原始 YAML 和订阅地址保持不变；若当前配置正在生效，内核将进行受控重载，失败尝试恢复原规则。', 'Source YAML and URL remain unchanged. The active core reloads if needed, with rollback on failure.'),
      L(this.lang, '校验并应用', 'Validate and apply'), false);
    if (!confirmed || !this.canOperate() || uid !== this.selectedUid) return;
    this.beginBusy('rules-apply', uid);
    try {
      await this.repo().applyDesktopRules(uid, rules);
      try { await this.draftStore().remove('rules-' + uid); } catch (_) { /* applied state remains authoritative */ }
      this.cancelRuleDraft();
      await this.refreshStore(false);
      this.notify('success', L(this.lang, '规则已应用并保存，原始订阅不变。', 'Rule choice applied and saved; source unchanged.'));
    } catch (e) {
      const detail = errorText(e);
      this.notify('error', (detail.includes('ROLLBACK_FAILED')
        ? L(this.lang, '规则应用失败且回滚未确认，请检查诊断，不要继续切换。', 'Rule apply failed and rollback is unconfirmed. Check diagnostics before further changes.')
        : L(this.lang, '规则未能应用，未确认新规则生效。', 'Rule override not applied; new rules are unconfirmed.')) + errorReason(e, this.lang));
    } finally { this.endBusy(); }
  }

  @State private draftVisible: boolean = false;
  @State private draftName: string = '';
  @State private draftYaml: string = '';
  @State private draftChecked: boolean = false;
  @State private draftSourceUid: string = '';
  @State private draftBaseline: string = '';
  private draftSavedSignature: string = '';
  private ruleSavedText: string = '';
  private sourceDraftSignature(): string { return JSON.stringify([this.draftName, this.draftYaml]); }
  private async closeManualDraft(): Promise<void> {
    if (this.sourceDraftSignature() !== this.draftSavedSignature && !(await this.confirmAction(
      L(this.lang, '关闭未保存的编辑？', 'Close unsaved editor?'), L(this.lang, '尚未保存的编辑将丢弃；已经保存的本机草稿仍保留。', 'Unsaved edits will be discarded; saved local drafts are kept.'), L(this.lang, '关闭', 'Close'), false))) return;
    this.cancelManualDraft();
  }
  private async closeRuleDraft(): Promise<void> {
    if (this.ruleDraftText !== this.ruleSavedText && !(await this.confirmAction(
      L(this.lang, '关闭未保存的规则编辑？', 'Close unsaved rule editor?'), L(this.lang, '尚未保存的编辑将丢弃，已经应用的规则不变。', 'Unsaved edits will be discarded; applied rules are unchanged.'), L(this.lang, '关闭', 'Close'), false))) return;
    this.cancelRuleDraft();
  }

  private async startManualDraft(): Promise<void> {
    if (!this.canOperate() || this.draftVisible) return;
    this.beginBusy('draft-open', '');
    try {
      const saved = await this.draftStore().read('new');
      this.draftName = saved?.name ?? ''; this.draftYaml = saved?.body ?? '';
      this.draftBaseline = ''; this.draftSourceUid = ''; this.draftChecked = false; this.draftVisible = true;
      this.draftSavedSignature = this.sourceDraftSignature();
      if (saved !== undefined) this.notify('info', L(this.lang, '已恢复上次保存的本机草稿。', 'Saved local draft restored.'));
    } catch (error) { this.notify('error', L(this.lang, '草稿无法读取，原草稿文件保留，未创建新草稿。', 'Draft could not be read; its file is retained and no replacement was created.') + errorReason(error, this.lang)); }
    finally { this.endBusy(); }
  }

  private async editLocalSource(): Promise<void> {
    const profile = this.selectedProfile();
    if (!this.canOperate() || this.draftVisible || !profile || profile.type !== ProfileType.Local) return;
    this.beginBusy('source-read', profile.uid);
    try {
      const body = await fileIo.readText(this.context.filesDir + '/profiles/' + profile.uid + '.yaml');
      const saved = await this.draftStore().read('source-' + profile.uid);
      this.draftSourceUid = profile.uid; this.draftName = saved?.name ?? profile.name;
      this.draftYaml = saved?.body ?? body; this.draftBaseline = saved?.baseline ?? body;
      this.draftChecked = false; this.draftVisible = true; this.importPane = 'manual';
      this.draftSavedSignature = this.sourceDraftSignature();
      if (saved !== undefined) this.notify('info', L(this.lang, '已恢复本机草稿；保存时会检查原文件是否发生变化。', 'Saved local draft restored; saving checks whether the source changed.'));
    } catch (error) { this.notify('error', L(this.lang, '无法读取本地配置或草稿，未修改原文件。', 'Could not read local source or draft; source unchanged.') + errorReason(error, this.lang)); }
    finally { this.endBusy(); }
  }

  private async saveManualDraft(): Promise<void> {
    if (!this.canOperate() || !this.draftVisible) return;
    this.beginBusy('draft-persist', this.draftSourceUid);
    try {
      await this.draftStore().write(this.draftKey(), { schema: 1, uid: this.draftSourceUid, name: this.draftName,
        body: this.draftYaml, baseline: this.draftBaseline, savedAt: Date.now() });
      this.draftSavedSignature = this.sourceDraftSignature();
      this.notify('success', L(this.lang, '草稿已保存到本机，重开编辑可恢复；未覆盖配置或应用。', 'Draft saved locally and can be restored; source and runtime unchanged.'));
    } catch (error) { this.notify('error', L(this.lang, '草稿保存失败（名称或大小超限、存储异常），当前编辑仍保留。', 'Draft not saved (name/size limit or storage failure); editor text retained.') + errorReason(error, this.lang)); }
    finally { this.endBusy(); }
  }

  private async resetManualDraft(): Promise<void> {
    if (!this.canOperate()) return;
    if (!(await this.confirmAction(L(this.lang, '丢弃草稿并重新读取？', 'Discard draft and reread?'),
      L(this.lang, '将删除本机保存的这份草稿并放弃当前编辑。原始配置不会修改。', 'Deletes this saved local draft and discards editor changes. The source profile is unchanged.'), L(this.lang, '丢弃并重读', 'Discard and reread'), true))) return;
    this.beginBusy('draft-reset', this.draftSourceUid);
    try {
      const body = this.draftSourceUid.length > 0
        ? await fileIo.readText(this.context.filesDir + '/profiles/' + this.draftSourceUid + '.yaml') : '';
      await this.draftStore().remove(this.draftKey());
      this.draftYaml = body; this.draftBaseline = body; this.draftChecked = false;
      this.draftName = this.findProfile(this.draftSourceUid)?.name ?? ''; this.draftSavedSignature = this.sourceDraftSignature();
      this.notify('success', L(this.lang, '已丢弃草稿并重新读取，原始配置未修改。', 'Draft discarded and source reread; original profile unchanged.'));
    } catch (error) { this.notify('error', L(this.lang, '重读失败，当前编辑内容保留。', 'Reread failed; editor text retained.') + errorReason(error, this.lang)); }
    finally { this.endBusy(); }
  }

  private async copyProfileDraft(): Promise<void> {
    if (!this.canOperate()) return;
    const profile = this.selectedProfile();
    if (profile === undefined) return;
    this.beginBusy('draft-read', profile.uid);
    try {
      const body = await fileIo.readText(this.context.filesDir + '/profiles/' + profile.uid + '.yaml');
      this.draftName = profile.name + L(this.lang, ' 本地副本', ' local copy');
      this.draftYaml = body;
      this.draftSourceUid = ''; this.draftBaseline = body;
      this.draftChecked = false;
      this.draftVisible = true; this.draftSavedSignature = this.sourceDraftSignature();
    } catch (error) {
      this.notify('error', L(this.lang, '读取配置正文失败。', 'Could not read profile YAML.') + errorReason(error, this.lang));
    } finally { this.endBusy(); }
  }

  private cancelManualDraft(): void {
    this.draftVisible = false;
    if (this.importPane === 'manual') this.importPane = '';
    this.draftYaml = '';
    this.draftName = '';
    this.draftChecked = false; this.draftSourceUid = ''; this.draftBaseline = '';
  }

  private async checkDraft(): Promise<void> {
    if (!this.canOperate() || !this.draftVisible) return;
    this.beginBusy('draft-check', '');
    this.draftChecked = false;
    try {
      await this.repo().checkDesktopContent(this.draftYaml);
      this.draftChecked = true;
      this.notify('success', L(this.lang, '草稿通过结构及内核解析检查，尚未写入或应用。', 'Draft passed structure and core parsing; nothing was saved or applied.'));
    } catch (error) {
      this.notify('error', L(this.lang, '草稿校验失败，未修改任何配置。', 'Draft validation failed; no profiles changed.') + errorReason(error, this.lang));
    } finally { this.endBusy(); }
  }

  private async saveDraftLocal(): Promise<void> {
    if (!this.canOperate() || !this.draftVisible) return;
    const key = this.draftKey();
    const sourceUid = this.draftSourceUid;
    if (sourceUid.length > 0 && !(await this.confirmAction(
      L(this.lang, '保存本地源配置？', 'Save local source?'),
      L(this.lang, '仅允许断开时保存；将校验并替换此本地 YAML，保留独立规则。不会主动连接，失败将恢复旧配置。', 'Only allowed while disconnected. Validates and replaces local YAML, preserving rule overrides. No connection is started; failures restore the old source.'),
      L(this.lang, '保存', 'Save'), false))) return;
    this.beginBusy('draft-save', sourceUid);
    try {
      const profile = sourceUid.length > 0
        ? await this.repo().updateDesktopLocal(sourceUid, this.draftName, this.draftYaml, this.draftBaseline,
          async (): Promise<void> => { await desktopCore.assertOfflineForRestore(); })
        : await this.repo().createDesktopLocal(this.draftName, this.draftYaml);
      try { await this.draftStore().remove(key); } catch (_) { /* source committed; old saved draft will be conflict checked */ }
      this.cancelManualDraft();
      await this.refreshStore(false); this.chooseProfile(profile.uid);
      this.notify('success', sourceUid.length > 0
        ? L(this.lang, '本地 YAML 已校验保存，未主动连接。', 'Local YAML validated and saved; no connection started.')
        : L(this.lang, '已保存为独立本地配置；不会覆盖原配置或主动连接。', 'Saved as a separate local profile; original unchanged and no connection started.'));
    } catch (error) {
      const code = errorText(error);
      this.notify('error', code.includes('DRAFT_CONFLICT')
        ? L(this.lang, '原文件已发生变化，未覆盖。请保留草稿，关闭后重新读取原文件。', 'Source changed; nothing overwritten. Keep the draft and reopen the source.')
        : code.includes('ROLLBACK_FAILED')
          ? (L(this.lang, '保存失败且回滚未确认，安全副本已保留；请先处理恢复，不要继续连接。', 'Save failed and rollback is unconfirmed. Safety snapshot retained; recover it before connecting.') + errorReason(error, this.lang))
          : (L(this.lang, '草稿未能保存；请检查名称、YAML，并确认已断开。编辑内容仍保留。', 'Draft not saved. Check name/YAML and confirm disconnection. Editor text retained.') + errorReason(error, this.lang)));
      await this.refreshStore(false);
    } finally { this.endBusy(); }
  }

  private async pickLocalFile(): Promise<void> {
    if (!this.canOperate()) return;
    this.beginBusy('file', '');
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      const uris: string[] = await new picker.DocumentViewPicker(this.context).select(options);
      if (uris.length === 0) {
        return;
      }
      const imported: Profile = await this.repo().importFromFile(uris[0]);
      await this.refreshStore(false);
      if (this.findProfile(imported.uid) !== undefined) this.chooseProfile(imported.uid);
      if (this.currentUid === imported.uid) {
        this.notify('success', L(this.lang, `已导入并校验「${imported.name}」为本地配置；仓库已将其设为首个当前配置，尚未加载内核。`, `Imported and validated “${imported.name}” as a local profile; the repository made it current because none existed. The core was not loaded.`));
      } else {
        this.notify('success', L(this.lang, `已导入并校验「${imported.name}」为本地配置；当前配置未改变，可在列表设为当前。`, `Imported and validated “${imported.name}” as a local profile. The current profile is unchanged; use Set current in the list when ready.`));
      }
    } catch (error) {
      this.notify('error', L(this.lang, '导入本机 YAML 失败：', 'Failed to import the local YAML file: ') + displayError(error, this.lang));
    } finally { this.endBusy(); }
  }

  private async importRemoteUrl(): Promise<void> {
    if (!this.canOperate()) return;
    const raw: string = this.urlInput.trim();
    if (raw.length === 0) { this.notify('error', L(this.lang, '请输入 HTTP(S) 订阅地址。', 'Enter an HTTP(S) subscription URL.')); return; }
    let allowInsecureHttp: boolean = false;
    const check = inspectSubscriptionUrl(raw);
    if (!check.valid) {
      if (!check.secure && check.host.length > 0) {
        const riskConfirmed: boolean = await this.confirmAction(
          L(this.lang, '通过 HTTP 导入订阅？', 'Import over HTTP?'),
          this.httpRisk(check.host, L(this.lang, '导入订阅', 'Importing this subscription ')),
          L(this.lang, '仍要导入', 'Import anyway'), true);
        if (!riskConfirmed) { this.notify('info', L(this.lang, '已取消导入订阅，未下载或保存任何内容。', 'Subscription import cancelled; nothing was downloaded or saved.')); return; }
        allowInsecureHttp = true;
      } else {
        this.notify('error', L(this.lang, '订阅地址无效：需要带有效主机名的 http:// 或 https:// 地址。', 'Invalid subscription URL: an http:// or https:// address with a valid host is required.'));
        return;
      }
    }
    this.beginBusy('url', '');
    try {
      const imported: Profile = await this.repo().importFromUrl(raw, allowInsecureHttp);
      this.urlInput = '';
      await this.refreshStore(false);
      if (this.findProfile(imported.uid) !== undefined) this.chooseProfile(imported.uid);
      if (this.currentUid === imported.uid) {
        this.notify('success', L(this.lang, `订阅「${imported.name}」已下载、校验并保存为首个当前配置，尚未加载内核。`, `Subscription “${imported.name}” was downloaded, validated and saved as the first current profile. The core was not loaded.`));
      } else {
        this.notify('success', L(this.lang, `订阅「${imported.name}」已下载、校验并保存；当前配置未改变。`, `Subscription “${imported.name}” was downloaded, validated and saved. The current profile is unchanged.`));
      }
    } catch (error) {
      this.notify('error', L(this.lang, '导入 URL 订阅失败：', 'URL subscription import failed: ') + displayError(error, this.lang));
    } finally { this.endBusy(); }
  }

  private shareFailureText(error: Object): string {
    if (error instanceof ShareLinkConvertError) {
      const detail: ShareLinkConvertError = error as ShareLinkConvertError;
      if (detail.errors.length > 0) {
        const rows: string[] = [];
        rows.push(L(this.lang, `分享链接未导入（发现 ${detail.errors.length} 个问题，整批未写入）：`, `Share links not imported (${detail.errors.length} issue(s); nothing was written):`));
        for (let i = 0; i < detail.errors.length && i < 6; i += 1) {
          rows.push(`L${detail.errors[i].line} [${detail.errors[i].scheme}] ${detail.errors[i].reason}`);
        }
        if (detail.errors.length > 6) rows.push(L(this.lang, `另有 ${detail.errors.length - 6} 条错误未显示。`, `${detail.errors.length - 6} more error(s) not shown.`));
        return rows.join('\n');
      }
    }
    return L(this.lang, '分享链接导入失败：', 'Share link import failed: ') + displayError(error, this.lang);
  }

  private async importShareLinks(): Promise<void> {
    if (!this.canOperate()) return;
    const raw: string = this.shareInput.trim();
    if (raw.length === 0) { this.notify('error', L(this.lang, '请粘贴至少一条节点分享链接。', 'Paste at least one proxy share link.')); return; }
    this.beginBusy('share', '');
    try {
      const imported: Profile = await this.repo().importFromShareLinks(raw);
      this.shareInput = '';
      await this.refreshStore(false);
      if (this.findProfile(imported.uid) !== undefined) this.chooseProfile(imported.uid);
      if (this.currentUid === imported.uid) {
        this.notify('success', L(this.lang, `分享链接已转换为 YAML 并保存为本地配置「${imported.name}」，同时成为首个当前配置；尚未加载内核。`, `Share links were converted to YAML and saved as local profile “${imported.name}”, the first current profile. The core was not loaded.`));
      } else {
        this.notify('success', L(this.lang, `分享链接已转换为 YAML 并保存为本地配置「${imported.name}」；当前配置未改变。`, `Share links were converted to YAML and saved as local profile “${imported.name}”. The current profile is unchanged.`));
      }
    } catch (error) {
      this.notify('error', this.shareFailureText(error));
    } finally { this.endBusy(); }
  }

  private async makeCurrent(uid: string): Promise<void> {
    if (!this.canOperate()) return;
    if (uid === this.currentUid) { this.notify('info', L(this.lang, '该配置已是当前配置。', 'This profile is already current.')); return; }
    this.beginBusy('current', uid);
    try {
      await this.repo().setCurrent(uid);
      await this.refreshStore(false);
      const message: string = this.coreSnap.phase !== 'disconnected'
        ? L(this.lang, '已设为当前并写入仓库索引。此操作不会重载内核；请在概览断开并重新连接，使运行中的连接改用新当前配置。', 'Set as current in the repository index. The core was not reloaded; disconnect and reconnect from Overview to apply it to the running session.')
        : L(this.lang, '已设为当前并写入仓库索引。仅切换当前选择，未连接或加载内核；在概览连接时使用此配置。', 'Set as current in the repository index. Only the current selection changed; the core was not connected or loaded. Overview will use it when you connect.');
      this.notify('success', message);
    } catch (error) {
      this.notify('error', L(this.lang, '设为当前失败：', 'Could not set the current profile: ') + displayError(error, this.lang));
    } finally { this.endBusy(); }
  }

  private async togglePinned(uid: string): Promise<void> {
    if (!this.canOperate()) return;
    const latest: Profile | undefined = this.findProfile(uid);
    if (latest === undefined) return;
    const nextPinned: boolean = !this.isPinned(latest);
    this.beginBusy('pin', uid);
    try {
      await this.repo().setPinned(uid, nextPinned);
      await this.refreshStore(false);
      this.notify('success', nextPinned
        ? L(this.lang, '已置顶：仅更新仓库 pinnedAt 用于排序，不切换当前配置，也不修改 YAML。', 'Pinned: only the repository pinnedAt sort field changed. The current profile and YAML were not changed.')
        : L(this.lang, '已取消置顶：仅更新排序元数据，当前配置与 YAML 未改变。', 'Unpinned: only sort metadata changed. The current profile and YAML were not changed.'));
    } catch (error) {
      this.notify('error', L(this.lang, '更新置顶状态失败：', 'Could not update pin state: ') + displayError(error, this.lang));
    } finally { this.endBusy(); }
  }

  private async toggleAutomatic(uid: string): Promise<void> {
    if (!this.canOperate()) return;
    const latest: Profile | undefined = this.findProfile(uid);
    if (latest === undefined) return;
    if (!canAutomaticallyCheck(latest)) {
      this.notify('error', L(this.lang, '自动检查不适用于此配置：仅远程订阅且地址为有效 HTTPS 时可开启。', 'Automatic checks are unavailable: only a remote profile with a valid HTTPS URL is eligible.'));
      return;
    }
    const enabled: boolean = latest.autoUpdate !== true;
    this.beginBusy('auto', uid);
    try {
      await this.repo().setAutomatic(uid, enabled);
      await this.refreshStore(false);
      this.notify('success', enabled
        ? L(this.lang, '已把自动检查设置为开启并保存到仓库；本操作不会立即启动一次检查。', 'Automatic checks are now enabled in the repository. This action does not immediately run a check.')
        : L(this.lang, '已把自动检查设置为关闭并保存到仓库；本操作不会停止已经在进行的更新。', 'Automatic checks are now disabled in the repository. This action does not stop an update already in progress.'));
    } catch (error) {
      this.notify('error', L(this.lang, '保存自动检查设置失败：', 'Could not save automatic-check preference: ') + displayError(error, this.lang));
    } finally { this.endBusy(); }
  }

  private async updateSubscription(profile: Profile): Promise<void> {
    if (!this.canOperate()) return;
    const latest: Profile | undefined = this.findProfile(profile.uid);
    if (latest === undefined || !this.isRemote(latest) || (latest.url ?? '').trim().length === 0) return;
    if (this.hasUid(this.rescueUids, latest.uid) || this.hasUid(this.cleanupUids, latest.uid)) {
      this.notify('error', L(this.lang, '此配置存在待恢复或待确认清理的安全副本，仓库暂不允许更新；请保留现状并先处理该副本。', 'This profile has a pending recovery or cleanup snapshot. The repository will not update it until that snapshot is resolved.'));
      return;
    }
    const rawUrl: string = (latest.url ?? '').trim();
    let allowInsecureHttp: boolean = false;
    const check = inspectSubscriptionUrl(rawUrl);
    if (!check.valid) {
      if (!check.secure && check.host.length > 0) {
        const riskConfirmed: boolean = await this.confirmAction(
          L(this.lang, '通过 HTTP 更新订阅？', 'Update over HTTP?'),
          this.httpRisk(check.host, L(this.lang, '更新订阅', 'Updating this subscription ')),
          L(this.lang, '仍要更新', 'Update anyway'), true);
        if (!riskConfirmed) { this.notify('info', L(this.lang, '已取消更新订阅，未下载或改写任何内容。', 'Subscription update cancelled; nothing was downloaded or changed.')); return; }
        allowInsecureHttp = true;
      } else {
        this.notify('error', L(this.lang, '无法更新：仓库保存的订阅地址无效或缺少主机名。请先编辑 URL。', 'Cannot update: the repository URL is invalid or has no host. Edit the URL first.'));
        return;
      }
    }
    this.beginBusy('update', latest.uid);
    try {
      const result: Profile = await this.repo().update(latest, allowInsecureHttp, false);
      await this.refreshStore(false);
      if (result.lastCheckResult === 'updated') {
        this.notify('success', L(this.lang, '订阅内容已更新并保存。若更新的是当前配置，仓库在内核重载步骤成功后才完成提交；具体结果以本次成功返回为准。', 'New subscription content was downloaded and saved. For the current profile the repository only commits after its core reload step succeeds.'));
      } else if (result.lastCheckResult === 'unchanged') {
        this.notify('success', L(this.lang, '订阅检查完成：下载内容与旧正文一致，未改写配置，仓库已记录本次检查时间和结果。', 'Subscription check finished: downloaded content matched the stored body. The repository recorded the check time and result.'));
      } else {
        this.notify('success', L(this.lang, '订阅更新流程已完成，仓库已保存检查记录。', 'The subscription update flow completed and the repository recorded the check.'));
      }
    } catch (error) {
      this.notify('error', L(this.lang, '更新订阅失败：', 'Subscription update failed: ') + displayError(error, this.lang));
      await this.refreshStore(false);
    } finally { this.endBusy(); }
  }

  private deleteBlockReason(profile: Profile): string {
    if (this.coreSnap.phase !== 'disconnected' && this.coreSnap.phase !== 'unconfigured') return L(this.lang, '内核仍引用此配置，暂不可删除。请先在概览断开连接，再刷新本页。', 'The core still references this profile. Disconnect from Overview and refresh this page before deleting it.');
    if (this.hasUid(this.rescueUids, profile.uid)) return L(this.lang, '此配置存在待恢复的安全副本，暂不可删除。', 'A safety snapshot for this profile is still pending recovery; it cannot be deleted yet.');
    if (this.hasUid(this.cleanupUids, profile.uid)) return L(this.lang, '此配置存在待确认清理的安全副本，暂不可删除。', 'A safety snapshot for this profile is still pending confirmed cleanup; it cannot be deleted yet.');
    return '';
  }

  private deleteButtonLabel(profile: Profile): string {
    if (this.coreUses(profile.uid)) return L(this.lang, '内核使用中', 'Used by core');
    if (this.hasUid(this.rescueUids, profile.uid) || this.hasUid(this.cleanupUids, profile.uid)) return L(this.lang, '待处理安全副本', 'Snapshot pending');
    return L(this.lang, '删除', 'Delete');
  }

  private canDelete(profile: Profile): boolean {
    return this.canOperate() && this.deleteBlockReason(profile).length === 0;
  }

  private async deleteProfile(profile: Profile): Promise<void> {
    if (!this.canOperate()) return;
    const latest: Profile | undefined = this.findProfile(profile.uid);
    if (latest === undefined) return;
    const blocked: string = this.deleteBlockReason(latest);
    if (blocked.length > 0) { this.notify('error', blocked); return; }
    const confirmed: boolean = await this.confirmAction(
      L(this.lang, '删除这项配置？', 'Delete this profile?'),
      L(this.lang, `将永久移除「${latest.name}」及本机编辑草稿。若为当前配置，仓库将选择剩余首项；若无剩余项则回到未配置。不会主动连接，历史流量保留。`, `Permanently removes “${latest.name}” and its local drafts. If current, the repository selects the first remaining profile, or becomes unconfigured when empty. No connection is started; traffic history is kept.`),
      L(this.lang, '确认删除', 'Delete profile'), true);
    if (!confirmed) { this.notify('info', L(this.lang, `已取消删除「${latest.name}」，配置保持不变。`, `Deletion of “${latest.name}” was cancelled; nothing changed.`)); return; }
    this.beginBusy('delete', latest.uid);
    try {
      await this.repo().deleteDesktop(latest, async (): Promise<void> => { await desktopCore.assertOfflineForRestore(); });
      try { await this.draftStore().remove('source-' + latest.uid); await this.draftStore().remove('rules-' + latest.uid); } catch (_) { /* no runtime effect from orphan drafts */ }
      await this.refreshStore(false);
      this.notify('success', L(this.lang, `已删除「${latest.name}」，当前选择已按剩余配置刷新，历史流量保留。`, `Deleted “${latest.name}”; current selection refreshed from remaining profiles. Traffic history retained.`));
    } catch (error) {
      this.notify('error', L(this.lang, '删除配置失败：', 'Could not delete the profile: ') + displayError(error, this.lang));
      await this.refreshStore(false);
    } finally { this.endBusy(); }
  }

  private openEdit(uid: string): void {
    if (this.active && this.busy.length > 0) return;
    if (this.editingUid.length > 0) {
      if (this.editingUid !== uid) this.notify('info', L(this.lang, '请先保存或取消当前编辑。', 'Save or cancel the current edit first.'));
      return;
    }
    const profile: Profile | undefined = this.findProfile(uid);
    if (profile === undefined) return;
    if (this.selectedUid !== uid) { this.selectedUid = uid; this.updateSelectedOverrideSummary(); void this.loadRulesFor(uid); }
    this.editingUid = uid;
    this.editingName = profile.name;
    this.editingDesc = profile.desc ?? '';
    this.editingUrl = profile.url ?? '';
    this.editError = '';
    this.notify('', '');
  }

  private cancelEdit(): void {
    if (this.busy.length > 0) return;
    this.editingUid = '';
    this.editingName = '';
    this.editingDesc = '';
    this.editingUrl = '';
    this.editError = '';
    this.notify('', '');
  }

  private async saveMetadata(): Promise<void> {
    if (!this.canSaveEdit()) return;
    const editing: Profile | undefined = this.findProfile(this.editingUid);
    if (editing === undefined) { this.cancelEdit(); return; }
    let allowInsecureHttp: boolean = false;
    const rawUrl: string = this.editingUrl.trim();
    const urlChanged: boolean = this.isRemote(editing) && rawUrl !== (editing.url ?? '');
    if (this.isRemote(editing)) {
      const check = inspectSubscriptionUrl(rawUrl);
      if (!check.valid) {
        if (!check.secure && check.host.length > 0) {
          const riskConfirmed: boolean = await this.confirmAction(
            L(this.lang, '保存 HTTP 订阅地址？', 'Save an HTTP subscription URL?'),
            this.httpRisk(check.host, L(this.lang, '保存远程订阅元数据', 'Saving this remote subscription metadata ')),
            L(this.lang, '仍要保存', 'Save anyway'), true);
          if (!riskConfirmed) { this.editError = ''; this.notify('info', L(this.lang, '已取消保存元数据，原配置信息保持不变。', 'Saving metadata was cancelled; the existing profile information is unchanged.')); return; }
          allowInsecureHttp = true;
        } else {
          const invalid: string = L(this.lang, '远程 URL 无效：需要带有效主机名的 http:// 或 https:// 地址。保存未执行。', 'Invalid remote URL: an http:// or https:// address with a valid host is required. Nothing was saved.');
          this.editError = invalid;
          this.notify('error', invalid);
          return;
        }
      }
    }
    this.beginBusy('save', editing.uid);
    this.editError = '';
    try {
      await this.repo().updateMetadata(editing.uid, this.editingName, this.isRemote(editing) ? rawUrl : (editing.url ?? ''), this.editingDesc, allowInsecureHttp);
      await this.refreshStore(false);
      this.editingUid = '';
      this.editingName = '';
      this.editingDesc = '';
      this.editingUrl = '';
      if (urlChanged) {
        this.notify('success', L(this.lang, '名称、描述与远程 URL 已保存到仓库元数据，未下载新配置。变更 URL 已使旧的检查记录、订阅用量与自动检查设置失效；规则摘要仍对应现有 YAML 正文。', 'Name, description and remote URL were saved as repository metadata; no new configuration was downloaded. Changing the URL cleared old check records, subscription usage and automatic-check preference; the rule summary still reflects the existing YAML body.'));
      } else if (this.isRemote(editing)) {
        this.notify('success', L(this.lang, '远程订阅的名称和描述已保存到仓库元数据；未修改 YAML 正文，也未执行下载或更新。', 'Remote profile name and description were saved as repository metadata. The YAML body was not modified and no download or update ran.'));
      } else {
        this.notify('success', L(this.lang, '本地配置的名称和描述已保存到仓库元数据；原始 YAML 正文未修改。', 'Local profile name and description were saved as repository metadata. The YAML body was not modified.'));
      }
    } catch (error) {
      const failure: string = L(this.lang, '保存配置信息失败：', 'Could not save profile metadata: ') + displayError(error, this.lang);
      this.editError = failure;
      this.notify('error', failure);
      await this.refreshStore(false);
    } finally { this.endBusy(); }
  }

  private originTitle(profile: Profile): string {
    if (profile.type === ProfileType.Remote) return L(this.lang, '远程订阅', 'Remote subscription');
    if (profile.type === ProfileType.Local) return L(this.lang, '本机 YAML', 'Local YAML');
    if (profile.type === ProfileType.Merge) return L(this.lang, '合并配置', 'Merge profile');
    if (profile.type === ProfileType.Script) return L(this.lang, '脚本配置', 'Script profile');
    return String(profile.type);
  }

  private remoteEndpoint(profile: Profile): string {
    const raw: string = (profile.url ?? '').trim();
    if (raw.length === 0) return L(this.lang, '未保存地址', 'No URL saved');
    const info = inspectSubscriptionUrl(raw, true);
    if (info.host.length === 0) return L(this.lang, '地址无效（主机缺失）', 'Invalid URL (missing host)');
    const lower: string = raw.toLowerCase();
    let scheme: string = '';
    if (lower.startsWith('http://')) scheme = 'http://';
    else if (lower.startsWith('https://')) scheme = 'https://';
    return scheme + info.host;
  }

  private sourceAddressText(profile: Profile): string {
    if (this.isRemote(profile)) return this.remoteEndpoint(profile);
    return L(this.lang, '本地正文（原 URI 未由仓库保存）', 'Local body (original URI not stored by repository)');
  }

  private originSummary(profile: Profile): string {
    if (this.isRemote(profile)) return this.remoteEndpoint(profile);
    return L(this.lang, '本机文件 / 分享转换（无远程 URL）', 'Local file / converted share links (no remote URL)');
  }

  private sourceNote(profile: Profile): string {
    if (this.isRemote(profile)) return L(this.lang, '来源为仓库保存的远程 URL；概览仅显示协议与主机，路径、参数和凭据在编辑时可查看。配置正文来自最近一次成功导入或更新的 YAML。', 'Source is the URL stored by the repository; this overview shows only scheme and host. Path, query and credentials are visible while editing. The YAML body comes from the latest successful import or update.');
    if (profile.type === ProfileType.Local) return L(this.lang, '仓库只保存复制或转换后的 YAML 与导入元数据，不保存原文件 URI、原始分享链接或凭据；描述由导入时生成或用户编辑，不能据此还原来源。', 'The repository stores only the copied or converted YAML and import metadata. It does not retain the original file URI, raw share links or credentials; the description is generated on import or edited by the user.');
    return L(this.lang, '此类型为仓库已有条目；本页只展示保存的来源元数据与 YAML 顶层摘要，不执行下载、合并或脚本。', 'This is an existing repository entry of another type. This page only shows stored origin metadata and top-level YAML sections; it does not download, merge or run scripts.');
  }

  private metadataUpdatedText(profile: Profile): string {
    return (profile.updated ?? 0) > 0 ? formatDateTime(profile.updated ?? 0) : L(this.lang, '未知（仓库未记录时间）', 'Unknown (no timestamp stored)');
  }

  private checkResultLabel(raw: string | undefined): string {
    if (raw === 'unchanged') return L(this.lang, '内容未变化', 'unchanged');
    if (raw === 'updated') return L(this.lang, '内容已更新', 'updated');
    if (raw === 'failed-retained') return L(this.lang, '失败，保留旧正文', 'failed; previous body retained');
    if (raw === 'rollback-failed') return L(this.lang, '失败，保留恢复副本待处理', 'failed; recovery snapshot pending');
    if (raw !== undefined && raw.length > 0) return raw;
    return L(this.lang, '结果未记录', 'result not recorded');
  }

  private lastCheckText(profile: Profile): string {
    if ((profile.lastCheckAt ?? 0) > 0) return `${formatDateTime(profile.lastCheckAt ?? 0)} · ${this.checkResultLabel(profile.lastCheckResult)}`;
    return L(this.lang, '尚无检查记录', 'No check recorded');
  }

  private automaticText(profile: Profile): string {
    if (!this.isRemote(profile)) return L(this.lang, '不适用（非远程订阅）', 'Not applicable (not remote)');
    if (!canAutomaticallyCheck(profile)) return profile.autoUpdate === true ? L(this.lang, '已保存开启，但地址不满足 HTTPS 条件', 'Saved on, but URL is not eligible HTTPS') : L(this.lang, '不可用（需有效 HTTPS 地址）', 'Unavailable (valid HTTPS URL required)');
    return profile.autoUpdate === true ? L(this.lang, '已开启', 'On') : L(this.lang, '已关闭', 'Off');
  }

  private automaticButtonText(profile: Profile): string {
    if (!this.isRemote(profile)) return L(this.lang, '不适用 · 仅远程 HTTPS', 'Unavailable · remote HTTPS only');
    if (!canAutomaticallyCheck(profile)) return L(this.lang, '不可开启 · 需有效 HTTPS', 'Unavailable · valid HTTPS required');
    return profile.autoUpdate === true ? L(this.lang, '已开启 · 点击关闭', 'On · click to turn off') : L(this.lang, '未开启 · 点击开启', 'Off · click to turn on');
  }

  private usedBytes(profile: Profile): number {
    const extra = profile.extra;
    if (extra === undefined) return 0;
    const upload: number = (extra.upload ?? 0) > 0 ? (extra.upload ?? 0) : 0;
    const down: number = (extra.download ?? 0) > 0 ? (extra.download ?? 0) : 0;
    return upload + down;
  }

  private quotaSummary(profile: Profile): string {
    if (!this.isRemote(profile)) return L(this.lang, '不适用 · 本地配置无订阅用量', 'Not applicable · no subscription quota');
    const extra = profile.extra;
    if (extra === undefined) return L(this.lang, '未接入/未知 · 仓库无用量字段', 'Unavailable / unknown · no usage recorded');
    const used: number = this.usedBytes(profile);
    const total: number = (extra.total ?? 0) > 0 ? (extra.total ?? 0) : 0;
    if (total > 0) return L(this.lang, `已用 ${formatBytes(used)} / 总量 ${formatBytes(total)}`, `Used ${formatBytes(used)} / total ${formatBytes(total)}`);
    return L(this.lang, `已用 ${formatBytes(used)} · 总量未提供`, `Used ${formatBytes(used)} · total not provided`);
  }

  private quotaRemainingText(profile: Profile): string {
    const extra = profile.extra;
    if (!this.isRemote(profile) || extra === undefined) return '';
    const total: number = (extra.total ?? 0) > 0 ? (extra.total ?? 0) : 0;
    if (total <= 0) return L(this.lang, '剩余：未知（服务端未提供总量）', 'Remaining: unknown (no total reported)');
    const used: number = this.usedBytes(profile);
    if (used >= total) return L(this.lang, '剩余：0 B（已用达到或超过总量）', 'Remaining: 0 B (used meets or exceeds total)');
    return L(this.lang, `剩余：${formatBytes(total - used)}`, `Remaining: ${formatBytes(total - used)}`);
  }

  private quotaBreakdown(profile: Profile): string {
    const extra = profile.extra;
    if (extra === undefined) return '';
    const upload: number = (extra.upload ?? 0) > 0 ? (extra.upload ?? 0) : 0;
    const down: number = (extra.download ?? 0) > 0 ? (extra.download ?? 0) : 0;
    return L(this.lang, `上行 ${formatBytes(upload)} · 下行 ${formatBytes(down)}`, `Upload ${formatBytes(upload)} · download ${formatBytes(down)}`);
  }

  private quotaExpireText(profile: Profile): string {
    const extra = profile.extra;
    if (!this.isRemote(profile) || extra === undefined) return L(this.lang, '未知', 'Unknown');
    const expire: number = extra.expire ?? 0;
    if (expire <= 0) return L(this.lang, '未提供（仓库无到期时间）', 'Not provided (no expiry recorded)');
    return formatDateTime(expire * 1000);
  }

  private proxyOverrides(profile: Profile): OverrideRow[] {
    const rows: OverrideRow[] = [];
    const map: Record<string, string> | undefined = profile.proxySelected;
    if (map === undefined) return rows;
    const keys: string[] = Object.keys(map).sort();
    for (let i = 0; i < keys.length; i += 1) {
      const group: string = keys[i];
      rows.push({ key: group, group: group, node: map[group] });
    }
    return rows;
  }

  private sectionNote(present: boolean, isArray: boolean, count: number): string {
    if (!present) return L(this.lang, '未定义（0 条）', 'Not defined (0 items)');
    if (!isArray) return L(this.lang, '顶层类型不是列表，无法摘要（未推断）', 'Top-level value is not a list; no summary inferred');
    if (count === 0) return L(this.lang, '空列表（0 条）', 'Empty list (0 items)');
    return L(this.lang, `${count} 条`, `${count} item${count === 1 ? '' : 's'}`);
  }

  private cappedText(shown: number, total: number): string {
    if (total <= shown) return '';
    return L(this.lang, `仅显示前 ${shown} 条，共 ${total} 条；完整内容未在本页展开。`, `Showing the first ${shown} of ${total}; the full list is not expanded here.`);
  }

  private topKeysText(): string {
    if (this.topKeyCount === 0) return L(this.lang, '无顶层键', 'No top-level keys');
    const shown: string[] = [];
    for (let i = 0; i < this.topKeys.length && i < TOP_KEY_LIMIT; i += 1) shown.push(this.topKeys[i]);
    if (this.topKeyCount > shown.length) shown.push(L(this.lang, `…另有 ${this.topKeyCount - shown.length} 个键`, `…plus ${this.topKeyCount - shown.length} more`));
    return shown.join(' · ');
  }

  private feedbackLabel(): string {
    if (this.feedback.kind === 'success') return L(this.lang, '已完成', 'Done');
    if (this.feedback.kind === 'error') return L(this.lang, '未完成', 'Error');
    if (this.feedback.kind === 'info') return L(this.lang, '提示', 'Notice');
    return '';
  }

  private feedbackBg(): string {
    if (this.feedback.kind === 'error') return this.p().dangerSoft;
    if (this.feedback.kind === 'success') return this.p().successSoft;
    if (this.feedback.kind === 'info') return this.p().warningSoft;
    return this.p().surfaceAlt;
  }

  private feedbackFg(): string {
    if (this.feedback.kind === 'error') return this.p().danger;
    if (this.feedback.kind === 'success') return this.p().success;
    if (this.feedback.kind === 'info') return this.p().warning;
    return this.p().text;
  }

  private busyText(): string {
    const uidName: string = this.findProfile(this.busyUid)?.name ?? this.busyUid;
    if (this.busy === 'refresh') return L(this.lang, '正在从仓库读取配置列表与磁盘状态…', 'Reading profiles and disk state from the repository…');
    if (this.busy === 'file') return L(this.lang, '正在选择、复制并校验本机 YAML 文件（上限 10 MiB）…', 'Selecting, copying and validating the local YAML file (up to 10 MiB)…');
    if (this.busy === 'url') return L(this.lang, '正在下载、校验并保存远程订阅…', 'Downloading, validating and saving the remote subscription…');
    if (this.busy === 'share') return L(this.lang, '正在逐条校验分享链接并转换为 YAML 保存…', 'Validating every share link and converting them to YAML…');
    if (this.busy === 'current') return L(this.lang, `正在将「${uidName}」设为当前并保存仓库索引…`, `Saving “${uidName}” as the current profile in the repository…`);
    if (this.busy === 'pin') return L(this.lang, '正在保存置顶排序元数据…', 'Saving pin sort metadata…');
    if (this.busy === 'update') return L(this.lang, `正在更新订阅「${uidName}」：下载、校验并提交，可能触发当前配置的内核重载…`, `Updating “${uidName}”: downloading, validating and committing; a current-profile update may reload the core…`);
    if (this.busy === 'auto') return L(this.lang, '正在保存自动检查设置…', 'Saving the automatic-check preference…');
    if (this.busy === 'delete') return L(this.lang, `正在从仓库删除「${uidName}」…`, `Deleting “${uidName}” from the repository…`);
    if (this.busy === 'save') return L(this.lang, '正在保存配置名称、描述与 URL 元数据…', 'Saving profile name, description and URL metadata…');
    return L(this.lang, '正在处理…', 'Working…');
  }

  private profileKey(profile: Profile): string {
    const extra = profile.extra;
    return [profile.uid, profile.name, profile.desc ?? '', profile.url ?? '', String(profile.updated ?? 0),
      String(profile.pinnedAt ?? 0), String(profile.autoUpdate === true), String(profile.lastCheckAt ?? 0),
      profile.lastCheckResult ?? '', String(extra?.total ?? -1), String(extra?.upload ?? -1), String(extra?.download ?? -1),
      String(extra?.expire ?? -1), String(profile.uid === this.currentUid),
      String(this.hasUid(this.rescueUids, profile.uid)), String(this.hasUid(this.cleanupUids, profile.uid)),
      String(profile.uid === this.selectedUid), String(this.coreUses(profile.uid)), this.busy,
      this.busyUid, this.editingUid].join('|');
  }

  @Builder private chip(label: string, bg: string, fg: string) {
    Text(label).fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor(fg).backgroundColor(bg)
      .padding({ left: 7, right: 7, top: 3, bottom: 3 }).borderRadius(5).margin({ right: 5, bottom: 4 })
  }

  @Builder private profileBadges(profile: Profile) {
    Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
      if (profile.uid === this.currentUid) this.chip(L(this.lang, '当前', 'Current'), this.p().accentSoft, this.p().accent)
      if (this.isPinned(profile)) this.chip(L(this.lang, '已置顶', 'Pinned'), this.p().warningSoft, this.p().warning)
      if (this.coreUses(profile.uid)) this.chip(L(this.lang, '内核引用中', 'Referenced by core'), this.p().successSoft, this.p().success)
      if (this.hasUid(this.rescueUids, profile.uid)) this.chip(L(this.lang, '待恢复', 'Recovery pending'), this.p().dangerSoft, this.p().danger)
      if (this.hasUid(this.cleanupUids, profile.uid)) this.chip(L(this.lang, '待清理确认', 'Cleanup pending'), this.p().warningSoft, this.p().warning)
      this.chip(this.isRemote(profile) ? L(this.lang, '远程', 'Remote') : L(this.lang, '本地', 'Local'), this.p().surfaceAlt, this.p().secondary)
    }.width('100%')
  }

  @Builder private header() {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Text(L(this.lang, '配置', 'Profiles')).fontSize(this.fs(25)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        Text(L(this.lang, '管理本机 YAML、远程订阅与分享链接；查看仓库来源、用户覆写和已保存规则摘要。', 'Manage local YAML, remote subscriptions and share links; inspect stored origins, user overrides and saved rule summaries.')).fontSize(this.fs(13)).fontColor(this.p().secondary)
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      Button(this.refreshing || this.busy === 'refresh' ? L(this.lang, '刷新中…', 'Refreshing…') : L(this.lang, '刷新列表', 'Refresh'))
        .height(Math.round(36 * this.fontScale)).fontSize(this.fs(13)).fontWeight(FontWeight.Medium)
        .fontColor(this.canOperate() && this.loaded ? this.p().accent : this.p().muted)
        .backgroundColor(this.canOperate() && this.loaded ? this.p().accentSoft : this.p().surfaceAlt)
        .type(ButtonType.Normal).borderRadius(8).padding({ left: 14, right: 14 })
        .enabled(this.canOperate() && this.loaded && !this.refreshing)
        .onClick(() => { void this.manualRefresh(); })
    }.width('100%').alignItems(VerticalAlign.Center)
  }

  @Builder private manualDraftPanel() {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Text(L(this.lang, '本地配置编辑器', 'Local profile editor')).fontSize(this.fs(16)).fontWeight(FontWeight.Bold).fontColor(this.p().text).layoutWeight(1)
        Button(L(this.lang, '所选配置另存草稿', 'Copy selected to draft')).type(ButtonType.Normal).height(33).fontSize(this.fs(13)).fontColor(this.p().text).backgroundColor(this.p().input).borderRadius(8)
          .enabled(this.canOperate() && this.selectedProfile() !== undefined && this.draftName.length === 0 && this.draftYaml.length === 0)
          .onClick(() => { void this.copyProfileDraft(); })
      }.width('100%')
      if (this.draftVisible) {
        Text(L(this.lang, '本地草稿包含原始配置内容，可能含节点凭据；仅在本机编辑。', 'Local draft may contain credentials. Edit on this device only.')).fontSize(this.fs(12)).fontColor(this.p().warning)
        TextInput({ placeholder: L(this.lang, '本地配置名称（1–80 字）', 'Local profile name (1–80 chars)'), text: this.draftName })
          .width('100%').height(38).fontSize(this.fs(13)).fontColor(this.p().text).backgroundColor(this.p().input).borderRadius(8).enabled(this.canOperate()).onChange((value: string) => { this.draftName = value; })
        TextArea({ placeholder: L(this.lang, '在此输入完整 YAML（包括 rules、proxies 等）', 'Enter complete YAML, including rules and proxies'), text: this.draftYaml })
          .width('100%').height(220).fontColor(this.p().text).backgroundColor(this.p().input).borderRadius(8).fontFamily('monospace').fontSize(this.fs(13)).enabled(this.canOperate())
          .onChange((value: string) => { this.draftYaml = value; this.draftChecked = false; })
        Row({ space: 8 }) {
          Button(this.draftChecked ? L(this.lang, '校验通过', 'Validated') : L(this.lang, '校验草稿', 'Validate draft')).type(ButtonType.Normal).height(36).fontSize(this.fs(13)).fontColor(this.p().text).backgroundColor(this.p().input).borderRadius(8).enabled(this.canOperate())
            .onClick(() => { void this.checkDraft(); })
          Button(this.draftSourceUid.length > 0 ? L(this.lang, '保存原配置', 'Save source') : L(this.lang, '保存为本地配置', 'Save local profile')).type(ButtonType.Normal).height(36).fontSize(this.fs(13)).fontColor('#FFFFFF').backgroundColor(this.p().accent).borderRadius(8).enabled(this.canOperate() && this.draftChecked && this.draftName.trim().length > 0)
            .onClick(() => { void this.saveDraftLocal(); })
          Button(L(this.lang, '保存草稿', 'Save draft')).type(ButtonType.Normal).height(36).fontSize(this.fs(13)).fontColor(this.p().accent).backgroundColor(this.p().input).borderRadius(8).enabled(this.canOperate()).onClick(() => { void this.saveManualDraft(); })
          Button(L(this.lang, '丢弃并重读', 'Discard and reread')).type(ButtonType.Normal).height(36).fontSize(this.fs(13)).fontColor(this.p().text).backgroundColor(this.p().input).borderRadius(8).enabled(this.canOperate()).onClick(() => { void this.resetManualDraft(); })
          Button(L(this.lang, '关闭编辑', 'Close editor')).type(ButtonType.Normal).height(36).fontSize(this.fs(13)).fontColor(this.p().text).backgroundColor(this.p().input).borderRadius(8).enabled(this.canOperate()).onClick(() => { void this.closeManualDraft(); })
        }.width('100%')
      }
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder private importPanel() {
    Column({ space: 12 }) {
      Flex({ wrap: FlexWrap.Wrap }) {
        Button(L(this.lang, '导入订阅', 'Import subscription')).type(ButtonType.Normal).height(36).fontSize(this.fs(13))
          .fontColor((this.importPane === 'url' || this.importPane.length === 0) ? '#FFFFFF' : this.p().text).backgroundColor((this.importPane === 'url' || this.importPane.length === 0) ? this.p().accent : this.p().input).borderRadius(8).margin({ right: 8, bottom: 5 })
          .enabled(this.canOperate() && !this.draftVisible).onClick((): void => { this.importPane = this.importPane === 'url' ? '' : 'url'; })
        Button(L(this.lang, '导入文件', 'Import file')).type(ButtonType.Normal).height(36).fontSize(this.fs(13))
          .fontColor(this.p().text).backgroundColor(this.p().input).borderRadius(8).margin({ right: 8, bottom: 5 })
          .enabled(this.canOperate() && !this.draftVisible).onClick((): void => { this.importPane = ''; void this.pickLocalFile(); })
        Button(L(this.lang, '手动新建', 'New YAML')).type(ButtonType.Normal).height(36).fontSize(this.fs(13))
          .fontColor(this.importPane === 'manual' ? '#FFFFFF' : this.p().text).backgroundColor(this.importPane === 'manual' ? this.p().accent : this.p().input).borderRadius(8).margin({ right: 8, bottom: 5 })
          .enabled(this.canOperate()).onClick((): void => { this.importPane = 'manual'; void this.startManualDraft(); })
        Button(L(this.lang, '分享链接', 'Share links')).type(ButtonType.Normal).height(36).fontSize(this.fs(13))
          .fontColor(this.importPane === 'share' ? '#FFFFFF' : this.p().text).backgroundColor(this.importPane === 'share' ? this.p().accent : this.p().input).borderRadius(8).margin({ right: 8, bottom: 5 })
          .enabled(this.canOperate() && !this.draftVisible).onClick((): void => { this.importPane = this.importPane === 'share' ? '' : 'share'; })
      }.width('100%')
      if (this.importPane === 'url') this.urlImportSection()
      else if (this.importPane === 'share') this.shareImportSection()
      else if (this.importPane === 'manual' || this.draftVisible) this.manualDraftPanel()
    }.width('100%').padding(this.importPane.length > 0 ? 14 : 0).backgroundColor(this.importPane.length > 0 ? this.p().surface : Color.Transparent).border({ width: this.importPane.length > 0 ? 1 : 0, color: this.p().border }).borderRadius(12).alignItems(HorizontalAlign.Start)
  }

  @Builder private localImportSection() {
    Column({ space: 7 }) {
      Text(L(this.lang, '本机 YAML 文件', 'Local YAML file')).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      Text(L(this.lang, '用系统文件选择器选择 .yaml / .yml；复制进应用目录并校验结构，单文件上限 10 MiB。导入为本地配置。', 'Pick a .yaml / .yml with the system file picker; it is copied into the app directory and validated, up to 10 MiB. Imported as local.')).fontSize(this.fs(12)).fontColor(this.p().secondary).lineHeight(Math.round(18 * this.fontScale)).width('100%')
      Button(this.busy === 'file' ? L(this.lang, '读取并校验中…', 'Reading and validating…') : L(this.lang, '选择 YAML 文件', 'Choose YAML file'))
        .height(Math.round(36 * this.fontScale)).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(8).padding({ left: 12, right: 12 })
        .fontColor(this.canOperate() ? this.p().accent : this.p().muted).backgroundColor(this.canOperate() ? this.p().accentSoft : this.p().surfaceAlt)
        .enabled(this.canOperate()).onClick(() => { void this.pickLocalFile(); })
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder private urlImportSection() {
    Column({ space: 7 }) {
      Text(L(this.lang, 'URL 订阅', 'Subscription URL')).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      TextInput({ placeholder: L(this.lang, 'https://example.com/subscription.yaml', 'https://example.com/subscription.yaml'), text: this.urlInput })
        .width('100%').height(Math.round(38 * this.fontScale)).fontSize(this.fs(13)).fontColor(this.p().text).placeholderColor(this.p().muted)
        .backgroundColor(this.p().input).borderRadius(8).border({ width: 1, color: this.p().border }).padding({ left: 10, right: 10 })
        .enabled(this.canOperate()).onChange((value: string) => { this.urlInput = value; })
      Row({ space: 8 }) {
        Button(this.busy === 'url' ? L(this.lang, '下载校验中…', 'Downloading…') : L(this.lang, '导入 URL 订阅', 'Import subscription'))
          .height(Math.round(36 * this.fontScale)).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(8).padding({ left: 12, right: 12 })
          .fontColor(this.canOperate() ? this.p().accent : this.p().muted).backgroundColor(this.canOperate() ? this.p().accentSoft : this.p().surfaceAlt)
          .enabled(this.canOperate()).onClick(() => { void this.importRemoteUrl(); })
      }.width('100%')
      Text(L(this.lang, '默认仅接受 HTTPS；HTTP 地址会先弹出明文风险确认。下载内容经仓库校验后保存，不自动连接内核。', 'HTTPS is required by default; an HTTP URL prompts for explicit plaintext-risk confirmation first. Validated content is saved without connecting the core.')).fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(Math.round(17 * this.fontScale)).width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder private shareImportSection() {
    Column({ space: 7 }) {
      Text(L(this.lang, '粘贴分享链接', 'Paste share links')).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      TextArea({ placeholder: L(this.lang, '每行一条 ss://、vmess://、vless://、trojan:// 等节点链接；任一无效则整批不写入。', 'One ss://, vmess://, vless://, trojan:// and other proxy link per line; any invalid link rejects the batch.'), text: this.shareInput })
        .width('100%').height(Math.round(70 * this.fontScale)).fontSize(this.fs(12)).fontColor(this.p().text).placeholderColor(this.p().muted)
        .backgroundColor(this.p().input).borderRadius(8).border({ width: 1, color: this.p().border }).padding(9)
        .enabled(this.canOperate()).onChange((value: string) => { this.shareInput = value; })
      Button(this.busy === 'share' ? L(this.lang, '校验转换中…', 'Converting…') : L(this.lang, '转换并保存为本地配置', 'Convert and save as local'))
        .height(Math.round(36 * this.fontScale)).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(8).padding({ left: 12, right: 12 })
        .fontColor(this.canOperate() ? this.p().accent : this.p().muted).backgroundColor(this.canOperate() ? this.p().accentSoft : this.p().surfaceAlt)
        .enabled(this.canOperate()).onClick(() => { void this.importShareLinks(); })
      Text(L(this.lang, '链接在本机转换为 YAML 保存；仓库不保存原始分享链接，不执行远程脚本。', 'Links are converted to YAML on-device; raw share links are not retained and no remote script is run.')).fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(Math.round(17 * this.fontScale)).width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder private profileRow(profile: Profile) {
    Column({ space: 8 }) {
      Row({ space: 10 }) {
        Column({ space: 4 }) {
          Text(profile.name).fontSize(this.fs(15)).fontWeight(FontWeight.Bold).fontColor(this.p().text).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
          Text(profile.uid === this.selectedUid ? this.originSummary(profile) : `${this.originTitle(profile)} · ${this.originSummary(profile)}`).fontSize(this.fs(12)).fontColor(this.p().secondary).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
        }.layoutWeight(1).alignItems(HorizontalAlign.Start).onClick(() => { this.selectProfile(profile.uid); })
        if (profile.uid === this.selectedUid) {
          Text(L(this.lang, '已选中', 'Selected')).fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor(this.p().accent).padding({ left: 7, right: 7, top: 3, bottom: 3 }).backgroundColor(this.p().accentSoft).borderRadius(5)
        }
      }.width('100%').alignItems(VerticalAlign.Top)
      this.profileBadges(profile)
      if ((profile.desc ?? '').trim().length > 0) {
        Text((profile.desc ?? '').trim()).fontSize(this.fs(12)).fontColor(this.p().secondary).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
      }
      Column({ space: 3 }) {
        Text(`${L(this.lang, '更新时间', 'Updated')} ${this.metadataUpdatedText(profile)} · ${L(this.lang, '自动检查', 'Auto-check')} ${this.automaticText(profile)}`).fontSize(this.fs(12)).fontColor(this.p().secondary).width('100%')
        Text(`${L(this.lang, '最近检查', 'Last check')} ${this.lastCheckText(profile)} · ${L(this.lang, '订阅用量', 'Usage')} ${this.quotaSummary(profile)}`).fontSize(this.fs(12)).fontColor(this.p().secondary).width('100%')
      }.width('100%').alignItems(HorizontalAlign.Start)
      Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
        Button(this.editingUid === profile.uid ? L(this.lang, '正在编辑', 'Editing') : L(this.lang, '编辑信息', 'Edit metadata'))
          .height(Math.round(32 * this.fontScale)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(7).padding({ left: 10, right: 10 }).margin({ right: 6, bottom: 4 })
          .fontColor(this.canOperate() ? this.p().accent : this.p().muted).backgroundColor(this.canOperate() ? this.p().accentSoft : this.p().surfaceAlt)
          .enabled(this.canOperate()).onClick(() => { this.openEdit(profile.uid); })
        Button(profile.uid === this.currentUid ? L(this.lang, '当前配置', 'Current') : (this.busy === 'current' && this.busyUid === profile.uid ? L(this.lang, '切换中…', 'Setting…') : L(this.lang, '设为当前', 'Set current')))
          .height(Math.round(32 * this.fontScale)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(7).padding({ left: 10, right: 10 }).margin({ right: 6, bottom: 4 })
          .fontColor(this.canOperate() && profile.uid !== this.currentUid ? this.p().accent : this.p().muted).backgroundColor(this.canOperate() && profile.uid !== this.currentUid ? this.p().accentSoft : this.p().surfaceAlt)
          .enabled(this.canOperate() && profile.uid !== this.currentUid).onClick(() => { void this.makeCurrent(profile.uid); })
        Button(this.busy === 'pin' && this.busyUid === profile.uid ? L(this.lang, '保存中…', 'Saving…') : (this.isPinned(profile) ? L(this.lang, '取消置顶', 'Unpin') : L(this.lang, '置顶', 'Pin')))
          .height(Math.round(32 * this.fontScale)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(7).padding({ left: 10, right: 10 }).margin({ right: 6, bottom: 4 })
          .fontColor(this.canOperate() ? this.p().text : this.p().muted).backgroundColor(this.canOperate() ? this.p().surfaceAlt : this.p().surfaceAlt)
          .enabled(this.canOperate()).onClick(() => { void this.togglePinned(profile.uid); })
        Button(!this.isRemote(profile) ? L(this.lang, '本地无需更新', 'Local · no update') : (this.hasUid(this.rescueUids, profile.uid) || this.hasUid(this.cleanupUids, profile.uid) ? L(this.lang, '待处理快照', 'Snapshot pending') : (this.busy === 'update' && this.busyUid === profile.uid ? L(this.lang, '更新中…', 'Updating…') : L(this.lang, '更新订阅', 'Update subscription'))))
          .height(Math.round(32 * this.fontScale)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(7).padding({ left: 10, right: 10 }).margin({ right: 6, bottom: 4 })
          .fontColor(this.canOperate() && this.isRemote(profile) && !this.hasUid(this.rescueUids, profile.uid) && !this.hasUid(this.cleanupUids, profile.uid) ? this.p().accent : this.p().muted)
          .backgroundColor(this.canOperate() && this.isRemote(profile) && !this.hasUid(this.rescueUids, profile.uid) && !this.hasUid(this.cleanupUids, profile.uid) ? this.p().accentSoft : this.p().surfaceAlt)
          .enabled(this.canOperate() && this.isRemote(profile) && !this.hasUid(this.rescueUids, profile.uid) && !this.hasUid(this.cleanupUids, profile.uid))
          .onClick(() => { void this.updateSubscription(profile); })
        Button(this.deleteButtonLabel(profile))
          .height(Math.round(32 * this.fontScale)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(7).padding({ left: 10, right: 10 }).margin({ right: 6, bottom: 4 })
          .fontColor(this.canDelete(profile) ? this.p().danger : this.p().muted).backgroundColor(this.canDelete(profile) ? this.p().dangerSoft : this.p().surfaceAlt)
          .enabled(this.canDelete(profile)).onClick(() => { void this.deleteProfile(profile); })
      }.width('100%')
    }.width('100%').padding(this.compact ? 11 : 12).backgroundColor(this.p().surface).borderRadius(10)
      .border({ width: profile.uid === this.selectedUid ? 1.5 : 1, color: profile.uid === this.selectedUid ? this.p().accent : this.p().border })
      .alignItems(HorizontalAlign.Start)
  }

  @Builder private listCard() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text(L(this.lang, '配置列表', 'Profile list')).fontSize(this.fs(15)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        Text(L(this.lang, `${this.profiles.length} 项`, `${this.profiles.length} total`)).fontSize(this.fs(12)).fontColor(this.p().muted)
        Blank()
        if (this.profiles.length > 0) {
          Text(this.currentUid.length > 0 ? L(this.lang, `当前：${this.currentName()}`, `Current: ${this.currentName()}`) : L(this.lang, '尚无当前配置', 'No current profile')).fontSize(this.fs(12)).fontColor(this.p().secondary).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: '55%' })
        }
      }.width('100%').alignItems(VerticalAlign.Center)
      if (this.profiles.length === 0) {
        Column({ space: 6 }) {
          Text(L(this.lang, '仓库中还没有配置', 'No profiles in the repository yet')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
          Text(L(this.lang, '从上方选择本机 YAML 文件、导入 URL 订阅，或粘贴节点分享链接。新配置只写入仓库，不会自动连接内核。', 'Choose a local YAML file, import a subscription URL, or paste share links above. New profiles are only saved to the repository; they do not connect the core automatically.')).fontSize(this.fs(12)).fontColor(this.p().secondary).lineHeight(Math.round(19 * this.fontScale)).textAlign(TextAlign.Center)
        }.width('100%').padding({ top: 28, bottom: 28, left: 12, right: 12 }).justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
      } else {
        ForEach(this.sortedProfiles(), (profile: Profile) => { this.profileRow(profile); }, (profile: Profile): string => this.profileKey(profile))
      }
      Text(L(this.lang, '排序：置顶条目优先（按 pinnedAt 倒序），未置顶时当前配置靠前。断开后允许删除当前或最后一项；存在待处理安全副本的条目不可删除，删除均需确认。', 'Order: pinned profiles first (newest pinnedAt), then current if unpinned. Current or last profiles can be deleted while disconnected; pending safety snapshots block deletion. Every deletion requires confirmation.')).fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(Math.round(17 * this.fontScale)).width('100%')
    }.width('100%').padding(this.compact ? 11 : 14).backgroundColor(this.p().surface).border({ width: 1, color: this.p().border }).borderRadius(14).alignItems(HorizontalAlign.Start)
  }

  @Builder private cardTitle(index: string, title: string, subtitle: string) {
    Row({ space: 8 }) {
      Column({ space: 1 }) {
        Text(title).fontSize(this.fs(14)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        Text(subtitle).fontSize(this.fs(11)).fontColor(this.p().muted)
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
    }.width('100%').alignItems(VerticalAlign.Center)
  }

  @Builder private factLine(label: string, value: string) {
    Row({ space: 8 }) {
      Text(label).fontSize(this.fs(12)).fontColor(this.p().muted).width(Math.round(86 * this.fontScale))
      Text(value).fontSize(this.fs(12)).fontColor(this.p().text).layoutWeight(1)
    }.width('100%').alignItems(VerticalAlign.Top)
  }

  @Builder private sourceCard(profile: Profile) {
    Column({ space: 10 }) {
      this.cardTitle('01', L(this.lang, '原始来源', 'Original source'), L(this.lang, '仓库保存的来源与身份元数据', 'Origin and identity metadata saved by the repository'))
      this.factLine(L(this.lang, '类型', 'Type'), this.originTitle(profile))
      this.factLine(L(this.lang, '来源地址', 'Source address'), this.sourceAddressText(profile))
      this.factLine(L(this.lang, '仓库正文', 'Stored body'), `profiles/${profile.uid}.yaml` + (this.isRemote(profile) ? L(this.lang, '（最近成功下载的正文）', ' (latest successfully downloaded body)') : ''))
      this.factLine(L(this.lang, '描述', 'Description'), (profile.desc ?? '').trim().length > 0 ? (profile.desc ?? '').trim() : L(this.lang, '空（未填写）', 'Empty (not set)'))
      this.factLine(L(this.lang, '元数据时间', 'Updated'), this.metadataUpdatedText(profile))
      Text(this.sourceNote(profile)).fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(Math.round(17 * this.fontScale)).width('100%')
    }.width('100%').padding(13).backgroundColor(this.p().surface).border({ width: 1, color: this.p().border }).borderRadius(12).alignItems(HorizontalAlign.Start)
  }

  @Builder private overridesCard(profile: Profile) {
    Column({ space: 10 }) {
      this.cardTitle('02', L(this.lang, '用户覆写', 'User overrides'), L(this.lang, '仓库真实字段；缺省即空，不推断运行时注入', 'Actual repository fields; absent means empty, no runtime injection inferred'))
      this.factLine(L(this.lang, '固定排序', 'Pinned sort'), this.isPinned(profile) ? L(this.lang, `已置顶 · pinnedAt=${profile.pinnedAt ?? 0}（${formatDateTime(profile.pinnedAt ?? 0)}）`, `Pinned · pinnedAt=${profile.pinnedAt ?? 0} (${formatDateTime(profile.pinnedAt ?? 0)})`) : L(this.lang, '未置顶（pinnedAt 为空或 0）', 'Not pinned (pinnedAt absent or 0)'))
      this.factLine(L(this.lang, '自动检查', 'Auto-check'), this.automaticText(profile))
      this.factLine(L(this.lang, '最近检查', 'Last check'), this.lastCheckText(profile))
      Row({ space: 8 }) {
        Button(this.busy === 'auto' ? L(this.lang, '保存设置中…', 'Saving…') : this.automaticButtonText(profile))
          .height(Math.round(32 * this.fontScale)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(7).padding({ left: 10, right: 10 })
          .fontColor(this.canOperate() && canAutomaticallyCheck(profile) ? this.p().accent : this.p().muted).backgroundColor(this.canOperate() && canAutomaticallyCheck(profile) ? this.p().accentSoft : this.p().surfaceAlt)
          .enabled(this.canOperate() && canAutomaticallyCheck(profile)).onClick(() => { void this.toggleAutomatic(profile.uid); })
      }.width('100%')
      Text(L(this.lang, '开启后，应用前台按订阅检查周期自动更新 HTTPS 订阅；也可手动点击“更新订阅”。', 'When enabled, eligible HTTPS subscriptions are checked periodically while the app is foregrounded. Use Update subscription to check now.')).fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(Math.round(17 * this.fontScale)).width('100%')
      Divider().color(this.p().border).strokeWidth(1)
      Text(L(this.lang, '节点选择覆写（proxySelected）', 'Proxy selection overrides (proxySelected)')).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      if (this.proxyOverrides(profile).length === 0) {
        Text(L(this.lang, '空：仓库未为此配置保存任何策略组到节点的选择覆写。', 'Empty: the repository has no saved group-to-proxy selection override for this profile.')).fontSize(this.fs(12)).fontColor(this.p().secondary).backgroundColor(this.p().surfaceAlt).padding(8).borderRadius(7).width('100%')
      } else {
        Column({ space: 5 }) {
          ForEach(this.proxyOverrides(profile), (row: OverrideRow) => {
            Row({ space: 8 }) {
              Text(row.group).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().secondary).layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              Text('→').fontSize(this.fs(12)).fontColor(this.p().muted)
              Text(row.node).fontSize(this.fs(12)).fontColor(this.p().text).layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.End)
            }.width('100%').padding({ left: 8, right: 8, top: 6, bottom: 6 }).backgroundColor(this.p().surfaceAlt).borderRadius(6).alignItems(VerticalAlign.Top)
          }, (row: OverrideRow): string => row.key)
        }.width('100%')
      }
      Text(L(this.lang, '仅展示仓库实际保存的用户偏好（名称、描述、URL、pinnedAt、proxySelected、autoUpdate）；未保存的覆写为空，不表示节点可用性或内核最终选择。', 'Only stored preferences are shown (name, description, URL, pinnedAt, proxySelected, autoUpdate). Missing overrides are empty and do not indicate node health or the core’s final choice.')).fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(Math.round(17 * this.fontScale)).width('100%')
    }.width('100%').padding(13).backgroundColor(this.p().surface).border({ width: 1, color: this.p().border }).borderRadius(12).alignItems(HorizontalAlign.Start)
  }

  @Builder private rulesCard(profile: Profile) {
    Column({ space: 10 }) {
      this.cardTitle('03', L(this.lang, '原始 YAML 规则摘要', 'Source YAML rule summary'), L(this.lang, '直接读取已保存 YAML 的 rules / proxies / proxy-groups 顶层列表', 'Top-level rules / proxies / proxy-groups read from the saved YAML'))
      if (this.ruleUid !== profile.uid || this.rulePhase === 'loading') {
        Row({ space: 8 }) {
          LoadingProgress().width(18).height(18).color(this.p().accent)
          Text(L(this.lang, '正在读取并解析仓库 YAML…', 'Reading and parsing the repository YAML…')).fontSize(this.fs(12)).fontColor(this.p().secondary)
        }.width('100%').padding({ top: 14, bottom: 14 }).justifyContent(FlexAlign.Center)
      } else if (this.rulePhase === 'error') {
        Column({ space: 8 }) {
          Text(L(this.lang, '无法读取或解析此配置的 YAML 正文：', 'Could not read or parse this profile’s YAML body: ')).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().danger)
          Text(this.ruleError).fontSize(this.fs(12)).fontColor(this.p().danger).width('100%')
          Button(L(this.lang, '重新读取规则摘要', 'Retry YAML summary')).height(Math.round(32 * this.fontScale)).fontSize(this.fs(12)).fontColor(this.p().danger).backgroundColor(this.p().dangerSoft).type(ButtonType.Normal).borderRadius(7).onClick(() => { void this.loadRulesFor(profile.uid); })
        }.width('100%').padding(10).backgroundColor(this.p().dangerSoft).borderRadius(8).alignItems(HorizontalAlign.Start)
      } else if (this.rulePhase === 'ready') {
        this.factLine(L(this.lang, '顶层键', 'Top-level keys'), this.topKeysText())
        Column({ space: 7 }) {
          Row({ space: 8 }) {
            Text('rules').fontSize(this.fs(13)).fontWeight(FontWeight.Bold).fontColor(this.p().text).layoutWeight(1)
            Text(this.sectionNote(this.rulesPresent, this.rulesIsArray, this.ruleCount)).fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor(this.ruleCount > 0 ? this.p().accent : this.p().muted).backgroundColor(this.ruleCount > 0 ? this.p().accentSoft : this.p().surface).padding({ left: 7, right: 7, top: 2, bottom: 2 }).borderRadius(5)
          }.width('100%').alignItems(VerticalAlign.Center)
          if (this.rulesIsArray && this.ruleCount > 0) {
            ForEach(this.ruleRows, (row: RuleRow) => {
              Text(`${row.index}. ${row.text}`).fontSize(this.fs(12)).fontColor(this.p().text).fontFamily('monospace').width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
            }, (row: RuleRow): string => `rule-${row.index}`)
          }
          if (this.cappedText(this.ruleRows.length, this.ruleCount).length > 0) {
            Text(this.cappedText(this.ruleRows.length, this.ruleCount)).fontSize(this.fs(11)).fontColor(this.p().muted).width('100%')
          }
        }.width('100%').padding(10).backgroundColor(this.p().surfaceAlt).borderRadius(8).alignItems(HorizontalAlign.Start)
        Column({ space: 7 }) {
          Row({ space: 8 }) {
            Text('proxies').fontSize(this.fs(13)).fontWeight(FontWeight.Bold).fontColor(this.p().text).layoutWeight(1)
            Text(this.sectionNote(this.proxiesPresent, this.proxiesIsArray, this.proxyCount)).fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor(this.proxyCount > 0 ? this.p().accent : this.p().muted).backgroundColor(this.proxyCount > 0 ? this.p().accentSoft : this.p().surface).padding({ left: 7, right: 7, top: 2, bottom: 2 }).borderRadius(5)
          }.width('100%').alignItems(VerticalAlign.Center)
          ForEach(this.proxyRows, (row: ProxyRow) => {
            Row({ space: 8 }) {
              Text(row.name).fontSize(this.fs(12)).fontColor(this.p().text).layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(row.kind).fontSize(this.fs(11)).fontColor(this.p().secondary)
            }.width('100%').alignItems(VerticalAlign.Center)
          }, (row: ProxyRow): string => `proxy-${row.index}`)
          if (this.cappedText(this.proxyRows.length, this.proxyCount).length > 0) {
            Text(this.cappedText(this.proxyRows.length, this.proxyCount)).fontSize(this.fs(11)).fontColor(this.p().muted).width('100%')
          }
        }.width('100%').padding(10).backgroundColor(this.p().surfaceAlt).borderRadius(8).alignItems(HorizontalAlign.Start)
        Column({ space: 7 }) {
          Row({ space: 8 }) {
            Text('proxy-groups').fontSize(this.fs(13)).fontWeight(FontWeight.Bold).fontColor(this.p().text).layoutWeight(1)
            Text(this.sectionNote(this.groupsPresent, this.groupsIsArray, this.groupCount)).fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor(this.groupCount > 0 ? this.p().accent : this.p().muted).backgroundColor(this.groupCount > 0 ? this.p().accentSoft : this.p().surface).padding({ left: 7, right: 7, top: 2, bottom: 2 }).borderRadius(5)
          }.width('100%').alignItems(VerticalAlign.Center)
          ForEach(this.groupRows, (row: GroupRow) => {
            Row({ space: 8 }) {
              Text(row.name).fontSize(this.fs(12)).fontColor(this.p().text).layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(row.kind).fontSize(this.fs(11)).fontColor(this.p().secondary)
              Text(row.members >= 0 ? L(this.lang, `${row.members} 成员`, `${row.members} member${row.members === 1 ? '' : 's'}`) : L(this.lang, '成员列表未知', 'members unknown')).fontSize(this.fs(11)).fontColor(this.p().muted)
            }.width('100%').alignItems(VerticalAlign.Center)
          }, (row: GroupRow): string => `group-${row.index}`)
          if (this.cappedText(this.groupRows.length, this.groupCount).length > 0) {
            Text(this.cappedText(this.groupRows.length, this.groupCount)).fontSize(this.fs(11)).fontColor(this.p().muted).width('100%')
          }
        }.width('100%').padding(10).backgroundColor(this.p().surfaceAlt).borderRadius(8).alignItems(HorizontalAlign.Start)
        Text(L(this.lang, '以上为仓库 YAML 的静态顶层摘要：规则只列前若干条，节点仅列名称与类型（不展示密码、UUID、密钥等凭据），策略组仅列名称、类型与成员数量。不代表内核运行时展开、合并或实际生效的最终规则，也未查询节点可用性。', 'This is a static top-level summary of the stored YAML: only leading rules and proxy names/types are shown (no passwords, UUIDs or keys); groups show name, type and member count only. It does not represent the core’s runtime expansion, merging or actually loaded rules, nor proxy availability.')).fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(Math.round(17 * this.fontScale)).width('100%')
      } else {
        Text(L(this.lang, '未选择配置，无法读取规则摘要。', 'No profile selected; no rule summary can be read.')).fontSize(this.fs(12)).fontColor(this.p().secondary).width('100%')
      }
    }.width('100%').padding(13).backgroundColor(this.p().surface).border({ width: 1, color: this.p().border }).borderRadius(12).alignItems(HorizontalAlign.Start)
  }

  @Builder private editCard(profile: Profile) {
    Column({ space: 10 }) {
      this.cardTitle('01', L(this.lang, '编辑配置信息', 'Edit profile metadata'), L(this.lang, '只改名称、描述与远程 URL；不改写 YAML 正文', 'Only name, description and remote URL; the YAML body is untouched'))
      Text(L(this.lang, '配置名称', 'Profile name')).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().secondary)
      TextInput({ placeholder: L(this.lang, '1–80 个字符（去除首尾空白）', '1–80 characters after trimming'), text: this.editingName })
        .width('100%').height(Math.round(38 * this.fontScale)).fontSize(this.fs(13)).fontColor(this.p().text).placeholderColor(this.p().muted)
        .backgroundColor(this.p().input).borderRadius(8).border({ width: 1, color: this.p().border }).padding({ left: 10, right: 10 })
        .enabled(this.busy.length === 0).onChange((value: string) => { this.editingName = value; this.editError = ''; })
      Text(L(this.lang, `已输入 ${this.editingName.length} 字符；仓库会去除首尾空白后按 1–80 字符校验。`, `${this.editingName.length} character(s) entered; the repository trims and validates 1–80 characters.`)).fontSize(this.fs(11)).fontColor(this.p().muted)
      Text(L(this.lang, '描述（可选）', 'Description (optional)')).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().secondary)
      TextArea({ placeholder: L(this.lang, '最多 500 个字符，可留空', 'Up to 500 characters; may be empty'), text: this.editingDesc })
        .width('100%').height(Math.round(76 * this.fontScale)).fontSize(this.fs(13)).fontColor(this.p().text).placeholderColor(this.p().muted)
        .backgroundColor(this.p().input).borderRadius(8).border({ width: 1, color: this.p().border }).padding(9)
        .enabled(this.busy.length === 0).onChange((value: string) => { this.editingDesc = value; this.editError = ''; })
      Text(L(this.lang, `已输入 ${this.editingDesc.length} 字符；去除首尾空白后上限 500 字符。`, `${this.editingDesc.length} character(s) entered; at most 500 after trimming.`)).fontSize(this.fs(11)).fontColor(this.p().muted)
      if (this.isRemote(profile)) {
        Text(L(this.lang, '远程订阅 URL', 'Remote subscription URL')).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().secondary)
        TextInput({ placeholder: 'https://…', text: this.editingUrl })
          .width('100%').height(Math.round(38 * this.fontScale)).fontSize(this.fs(13)).fontColor(this.p().text).placeholderColor(this.p().muted)
          .backgroundColor(this.p().input).borderRadius(8).border({ width: 1, color: this.p().border }).padding({ left: 10, right: 10 })
          .enabled(this.busy.length === 0).onChange((value: string) => { this.editingUrl = value; this.editError = ''; })
        Text(L(this.lang, '此处显示完整 URL（可能包含订阅令牌）。保存元数据不会下载新订阅；更改 URL 会清除旧检查记录、自动检查设置与订阅用量，HTTP 地址需额外确认。', 'The full URL is shown here while editing and may contain a subscription token. Saving metadata does not download anything; changing the URL clears old check records, automatic-check preference and quota. HTTP requires extra confirmation.')).fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(Math.round(17 * this.fontScale)).width('100%')
      } else {
        Text(L(this.lang, '这是本地配置，不保存远程 URL。只可修改名称与描述；原始 YAML、代理节点与规则不会在此编辑。', 'This is a local profile and has no remote URL. Only name and description can be changed; the original YAML, proxies and rules are not edited here.')).fontSize(this.fs(12)).fontColor(this.p().secondary).backgroundColor(this.p().surfaceAlt).padding(9).borderRadius(7).width('100%')
      }
      if (this.editError.length > 0) {
        Text(this.editError).fontSize(this.fs(12)).fontColor(this.p().danger).backgroundColor(this.p().dangerSoft).padding(9).borderRadius(7).width('100%')
      }
      Row({ space: 8 }) {
        Button(this.busy === 'save' ? L(this.lang, '保存中…', 'Saving…') : L(this.lang, '保存元数据', 'Save metadata'))
          .height(Math.round(36 * this.fontScale)).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(8).padding({ left: 14, right: 14 })
          .fontColor(this.canSaveEdit() ? this.p().accent : this.p().muted).backgroundColor(this.canSaveEdit() ? this.p().accentSoft : this.p().surfaceAlt)
          .enabled(this.canSaveEdit()).onClick(() => { void this.saveMetadata(); })
        Button(L(this.lang, '取消编辑', 'Cancel edit')).height(Math.round(36 * this.fontScale)).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(8).padding({ left: 14, right: 14 })
          .fontColor(this.canSaveEdit() ? this.p().secondary : this.p().muted).backgroundColor(this.p().surfaceAlt).border({ width: 1, color: this.p().border })
          .enabled(this.canSaveEdit()).onClick(() => { this.cancelEdit(); })
      }.width('100%')
    }.width('100%').padding(13).backgroundColor(this.p().surface).border({ width: 1.5, color: this.p().accent }).borderRadius(12).alignItems(HorizontalAlign.Start)
  }

  @Builder private inspectorHeader(profile: Profile) {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Column({ space: 3 }) {
          Text(this.editingUid === profile.uid ? L(this.lang, '配置检查器 · 正在编辑', 'Profile inspector · editing') : L(this.lang, '配置检查器', 'Profile inspector')).fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor(this.p().muted)
          Text(profile.name).fontSize(this.fs(19)).fontWeight(FontWeight.Bold).fontColor(this.p().text).width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        if (this.editingUid !== profile.uid) {
          Button(L(this.lang, '编辑', 'Edit')).height(Math.round(32 * this.fontScale)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(7).padding({ left: 11, right: 11 })
            .fontColor(this.canOperate() ? this.p().accent : this.p().muted).backgroundColor(this.canOperate() ? this.p().accentSoft : this.p().surfaceAlt)
            .enabled(this.canOperate()).onClick(() => { this.openEdit(profile.uid); })
        }
      }.width('100%').alignItems(VerticalAlign.Top)
      this.profileBadges(profile)
      if (this.editingUid !== profile.uid) {
        Row({ space: 8 }) {
          if (profile.uid !== this.currentUid) {
            Button(this.busy === 'current' ? L(this.lang, '切换中…', 'Setting…') : L(this.lang, '设为当前配置', 'Set as current')).height(Math.round(32 * this.fontScale)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).type(ButtonType.Normal).borderRadius(7).padding({ left: 11, right: 11 })
              .fontColor(this.canOperate() ? this.p().accent : this.p().muted).backgroundColor(this.canOperate() ? this.p().accentSoft : this.p().surfaceAlt)
              .enabled(this.canOperate()).onClick(() => { void this.makeCurrent(profile.uid); })
          } else {
            Text(L(this.lang, '仓库当前配置：是。设为当前只切换仓库选择，不自动加载或重载内核。', 'Repository current: yes. Setting current only changes the repository selection; it does not load or reload the core.')).fontSize(this.fs(11)).fontColor(this.p().secondary).layoutWeight(1)
          }
        }.width('100%').alignItems(VerticalAlign.Center)
      }
      if (this.coreSnap.phase !== 'disconnected') {
        Text(this.coreUses(profile.uid)
          ? L(this.lang, `内核当前引用此配置（阶段：${this.coreSnap.phase}）。删除受保护；切换仓库当前项后需在概览断开并重连。`, `The core currently references this profile (phase: ${this.coreSnap.phase}). Deletion is protected; after changing current, disconnect and reconnect from Overview.`)
          : L(this.lang, `内核正在使用其他配置（阶段：${this.coreSnap.phase}${this.coreSnap.profileName.length > 0 ? `，${this.coreSnap.profileName}` : ''}）。切换当前项不会替换正在运行的配置。`, `The core is using another profile (phase: ${this.coreSnap.phase}${this.coreSnap.profileName.length > 0 ? `, ${this.coreSnap.profileName}` : ''}). Changing current does not replace the running profile.`)).fontSize(this.fs(11)).fontColor(this.coreUses(profile.uid) ? this.p().warning : this.p().secondary).backgroundColor(this.coreUses(profile.uid) ? this.p().warningSoft : this.p().surfaceAlt).padding(8).borderRadius(7).width('100%')
      }
    }.width('100%').padding(13).backgroundColor(this.p().surface).border({ width: 1, color: this.p().border }).borderRadius(12).alignItems(HorizontalAlign.Start)
  }

  @Builder private ruleDraftPanel() {
    Column({ space: 8 }) {
      Text(this.savedRuleCount < 0
        ? L(this.lang, '独立规则：继承原始配置', 'Rule override: inherit source')
        : L(this.lang, '独立规则：已保存 ' + this.savedRuleCount.toString() + ' 条', 'Rule override: ' + this.savedRuleCount.toString() + ' saved'))
        .fontSize(this.fs(12)).fontColor(this.p().secondary)
      Button(L(this.lang, '编辑独立规则', 'Edit rule override')).fontSize(this.fs(13)).enabled(this.canOperate())
        .onClick(() => { void this.openRuleDraft(); })
      if (this.ruleDraftUid === this.selectedUid) {
        Text(L(this.lang, '每行一条，按顺序匹配；可以添加、删除、调整顺序。以下为拟应用的覆写规则，系统安全策略仍由内核统一处理。', 'One rule per line, in priority order. Add, delete or reorder. This is the proposed override; system safety policies still apply.'))
          .fontSize(this.fs(11)).fontColor(this.p().secondary)
        Row({ space: 8 }) {
          Select(this.ruleTypeOptions()).value(this.ruleFormType).font({ size: this.fs(12) }).backgroundColor(this.p().input).fontColor(this.p().text).menuBackgroundColor(this.p().surface).optionBgColor(this.p().surface).optionFontColor(this.p().text).enabled(this.canOperate())
            .onSelect((index: number) => { this.ruleFormType = DESKTOP_RULE_TYPES[index]; })
          TextInput({ text: this.ruleFormValue, placeholder: L(this.lang, '匹配值', 'Match value') }).fontSize(this.fs(12)).height(34).layoutWeight(1)
            .enabled(this.canOperate() && this.ruleFormType !== 'MATCH').onChange((value: string) => { this.ruleFormValue = value; })
          Select(this.ruleTargetOptions()).value(this.ruleFormTarget).font({ size: this.fs(12) }).backgroundColor(this.p().input).fontColor(this.p().text).menuBackgroundColor(this.p().surface).optionBgColor(this.p().surface).optionFontColor(this.p().text).enabled(this.canOperate())
            .onSelect((index: number) => { this.ruleFormTarget = this.ruleTargets[index]; })
          Button(this.ruleFormIndex < 0 ? L(this.lang, '添加', 'Add') : L(this.lang, '更新', 'Update')).fontSize(this.fs(12)).height(34).enabled(this.canOperate())
            .onClick(() => { this.saveStructuredRule(); })
        }.width('100%')
        TextInput({ text: this.ruleFilter, placeholder: L(this.lang, '搜索草稿规则（最多展示 100 项，全文编辑保留全部）', 'Search draft rules (up to 100 rows; full text retains all)') })
          .fontSize(this.fs(12)).height(34).onChange((value: string) => { this.ruleFilter = value; })
        Scroll() {
          Column({ space: 4 }) {
            ForEach(this.visibleRuleDraftRows(), (row: RuleRow) => {
              Row({ space: 5 }) {
                Text((row.index + 1).toString() + '  ' + row.text).fontFamily('monospace').fontSize(this.fs(11)).fontColor(this.p().text).layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
                Button(L(this.lang, '编辑', 'Edit')).height(28).fontSize(this.fs(11)).enabled(this.canOperate()).onClick(() => { this.editStructuredRule(row); })
                Button('↑').height(28).fontSize(this.fs(11)).accessibilityText(L(this.lang, '提高优先级', 'Move earlier')).enabled(this.canOperate() && row.index > 0).onClick(() => { this.moveRule(row, -1); })
                Button('↓').height(28).fontSize(this.fs(11)).accessibilityText(L(this.lang, '降低优先级', 'Move later')).enabled(this.canOperate() && row.index < splitDesktopRules(this.ruleDraftText).length - 1).onClick(() => { this.moveRule(row, 1); })
                Button(L(this.lang, '删除', 'Delete')).height(28).fontSize(this.fs(11)).fontColor(this.p().danger).enabled(this.canOperate()).onClick(() => { this.removeRule(row); })
              }.width('100%').padding(4).backgroundColor(row.index === this.ruleFormIndex ? this.p().accentSoft : this.p().surfaceAlt).borderRadius(6)
            }, (row: RuleRow): string => row.index.toString() + ':' + row.text)
          }.width('100%')
        }.width('100%').height(180).scrollBar(BarState.Auto)
        TextArea({ text: this.ruleDraftText, placeholder: 'DOMAIN-SUFFIX,example.com,DIRECT' })
          .width('100%').height(220).fontFamily('monospace').fontSize(this.fs(12)).enabled(this.canOperate())
          .onChange((value: string) => { this.ruleDraftText = value; })
        Flex({ wrap: FlexWrap.Wrap }) {
          Button(L(this.lang, '校验并应用', 'Validate and apply')).fontSize(this.fs(12)).enabled(this.canOperate())
            .onClick(() => { void this.applyRuleDraft(false); })
          Button(L(this.lang, '恢复继承', 'Inherit source')).fontSize(this.fs(12)).enabled(this.canOperate())
            .onClick(() => { void this.applyRuleDraft(true); })
          Button(L(this.lang, '保存规则草稿', 'Save rule draft')).fontSize(this.fs(12)).enabled(this.canOperate()).onClick(() => { void this.saveRuleDraft(); })
          Button(L(this.lang, '关闭编辑', 'Close editor')).fontSize(this.fs(12)).enabled(this.canOperate())
            .onClick(() => { void this.closeRuleDraft(); })
        }
      }
    }.width('100%').padding(13).backgroundColor(this.p().surface).borderRadius(12).alignItems(HorizontalAlign.Start)
  }

  @State private parameterUid: string = '';
  @State private parameterLog: string = '';
  @State private parameterDelay: string = '';
  @State private savedParameterLog: string = '';
  @State private savedParameterDelay: string = '';
  @State private savedRuleCount: number = -1;
  private updateSelectedOverrideSummary(): void {
    const profile = this.selectedProfile();
    const value = profile?.desktopConfigOverride;
    this.savedParameterLog = value !== undefined && typeof value['log-level'] === 'string' ? value['log-level'] as string : '';
    this.savedParameterDelay = value !== undefined && typeof value['unified-delay'] === 'boolean' ? (value['unified-delay'] === true ? 'on' : 'off') : '';
    this.savedRuleCount = profile?.desktopRuleOverride?.length ?? -1;
  }
  private openParameterDraft(): void {
    const profile = this.selectedProfile();
    if (!this.canOperate() || profile === undefined) return;
    const value = profile.desktopConfigOverride;
    this.parameterUid = profile.uid;
    this.parameterLog = value !== undefined && typeof value['log-level'] === 'string' ? value['log-level'] as string : '';
    this.parameterDelay = value !== undefined && typeof value['unified-delay'] === 'boolean' ? (value['unified-delay'] === true ? 'on' : 'off') : '';
  }
  private async applyParameterDraft(): Promise<void> {
    if (!this.canOperate() || this.parameterUid !== this.selectedUid) return;
    const uid = this.parameterUid;
    const value: Record<string, Object | undefined> = {};
    if (this.parameterLog.length > 0) value['log-level'] = this.parameterLog;
    if (this.parameterDelay.length > 0) value['unified-delay'] = this.parameterDelay === 'on';
    if (!(await this.confirmAction(L(this.lang, '应用此配置的独立参数？', 'Apply independent profile settings?'),
      L(this.lang, '仅覆盖日志级别和延迟统计方式，不修改订阅原文或监听/权限；当前配置会受控重载，失败尝试回退。', 'Overrides log level and delay measurement only. Source, listeners and permissions are unchanged. Current profile reloads with rollback on failure.'), L(this.lang, '校验并应用', 'Validate and apply'), false))) return;
    this.beginBusy('parameters-apply', uid);
    try {
      const persisted = await this.repo().applyDesktopConfigOverrides(uid, Object.keys(value).length > 0 ? value : undefined);
      // Explicitly replace observed array and use only actual readback data for panel state.
      this.profiles = this.profiles.map((profile: Profile): Profile => profile.uid === uid ? persisted : profile);
      this.updateSelectedOverrideSummary();
      this.parameterUid = ''; await this.refreshStore(false);
      this.notify('success', L(this.lang, '独立参数已保存，订阅更新不会覆盖；原始内容未修改。', 'Independent settings saved and survive subscription updates; source unchanged.'));
    } catch (error) {
      this.notify('error', (errorText(error).includes('ROLLBACK_FAILED')
        ? L(this.lang, '参数应用失败且回退未确认，请先检查诊断。', 'Parameter apply failed and rollback is unconfirmed. Check diagnostics first.')
        : L(this.lang, '参数未应用成功，原设置已保留或恢复。', 'Parameters not applied; prior settings retained or restored.')) + errorReason(error, this.lang));
    } finally { this.endBusy(); }
  }
  @Builder private parameterDraftPanel() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Text(L(this.lang, '此配置的独立参数', 'Independent profile settings')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text).layoutWeight(1)
        Button(L(this.lang, '编辑参数', 'Edit settings')).fontSize(this.fs(12)).height(32).type(ButtonType.Normal).fontColor(this.p().accent).backgroundColor(this.p().input).enabled(this.canOperate()).onClick(() => { this.openParameterDraft(); })
      }.width('100%')
      Text(L(this.lang, '只开放已核实的日志级别、统一延迟；其余字段沿用来源与全局安全设置。订阅更新保留这些选择。', 'Only verified log level and unified delay are exposed. Other fields inherit source and global safety settings. Subscription updates retain these choices.')).fontSize(this.fs(11)).fontColor(this.p().secondary)
      if (this.parameterUid === this.selectedUid) {
        Row({ space: 8 }) {
          Text(L(this.lang, '日志级别', 'Log level')).fontSize(this.fs(12)).fontColor(this.p().text).layoutWeight(1)
          Select([{ value: L(this.lang, '沿用原配置', 'Inherit source') }, { value: 'silent' }, { value: 'error' }, { value: 'warning' }, { value: 'info' }, { value: 'debug' }])
            .value(this.parameterLog.length > 0 ? this.parameterLog : L(this.lang, '沿用原配置', 'Inherit source')).font({ size: this.fs(12) }).backgroundColor(this.p().input).fontColor(this.p().text).menuBackgroundColor(this.p().surface).optionBgColor(this.p().surface).optionFontColor(this.p().text).enabled(this.canOperate())
            .onSelect((index: number) => { this.parameterLog = ['', 'silent', 'error', 'warning', 'info', 'debug'][index]; })
        }.width('100%')
        Row({ space: 8 }) {
          Text(L(this.lang, '统一延迟', 'Unified delay')).fontSize(this.fs(12)).fontColor(this.p().text).layoutWeight(1)
          Select([{ value: L(this.lang, '沿用原配置', 'Inherit source') }, { value: L(this.lang, '开启', 'On') }, { value: L(this.lang, '关闭', 'Off') }])
            .value(this.parameterDelay === 'on' ? L(this.lang, '开启', 'On') : this.parameterDelay === 'off' ? L(this.lang, '关闭', 'Off') : L(this.lang, '沿用原配置', 'Inherit source')).font({ size: this.fs(12) }).backgroundColor(this.p().input).fontColor(this.p().text).menuBackgroundColor(this.p().surface).optionBgColor(this.p().surface).optionFontColor(this.p().text).enabled(this.canOperate())
            .onSelect((index: number) => { this.parameterDelay = ['', 'on', 'off'][index]; })
        }.width('100%')
        Row({ space: 8 }) {
          Button(L(this.lang, '校验并应用', 'Validate and apply')).fontSize(this.fs(12)).height(32).enabled(this.canOperate()).onClick(() => { void this.applyParameterDraft(); })
          Button(L(this.lang, '取消', 'Cancel')).fontSize(this.fs(12)).height(32).enabled(this.canOperate()).onClick(() => { this.parameterUid = ''; })
        }.width('100%')
      } else {
        Text(L(this.lang, '日志级别：', 'Log level: ') + (this.savedParameterLog.length > 0 ? this.savedParameterLog : L(this.lang, '沿用原配置', 'Inherit source')))
          .fontSize(this.fs(12)).fontColor(this.p().text)
        Text(L(this.lang, '统一延迟：', 'Unified delay: ') + (this.savedParameterDelay === 'on' ? L(this.lang, '开启', 'On') : this.savedParameterDelay === 'off' ? L(this.lang, '关闭', 'Off') : L(this.lang, '沿用原配置', 'Inherit source')))
          .fontSize(this.fs(12)).fontColor(this.p().text)
      }
    }.width('100%').padding(13).backgroundColor(this.p().surface).borderRadius(12).alignItems(HorizontalAlign.Start)
  }

  private clearPreview(): void {
    this.previewEpoch++;
    this.previewUid = ''; this.previewKind = ''; this.previewText = ''; this.previewBusy = false; this.previewReveal = false;
  }

  private previewShown(kind: string): boolean {
    return this.previewUid === this.selectedUid && (kind === 'source' ? this.previewKind === 'source' : this.previewKind.length > 0 && this.previewKind !== 'source');
  }

  private async revealPreview(kind: string): Promise<void> {
    if (!this.canOperate()) return;
    const epoch = this.previewEpoch;
    const uid = this.selectedUid;
    const reveal = !this.previewReveal;
    if (reveal && !(await this.confirmAction(L(this.lang, '显示敏感配置？', 'Reveal sensitive configuration?'),
      L(this.lang, '可能显示节点凭据、订阅地址及网络信息。仅在本机显示，不写入日志或上传。截图分享前请先隐藏。', 'May reveal proxy credentials, subscription URLs and network details. Displayed locally only, never logged or uploaded. Hide before sharing screenshots.'), L(this.lang, '显示', 'Reveal'), false))) return;
    if (!this.pageAlive || epoch !== this.previewEpoch || uid !== this.selectedUid) return;
    await this.openYamlPreview(kind, reveal);
  }

  private async openYamlPreview(kind: string, reveal: boolean = false): Promise<void> {
    if (this.previewBusy || !this.canOperate()) return;
    const profile = this.selectedProfile();
    if (!profile) return;
    this.clearPreview();
    const epoch = this.previewEpoch;
    this.previewBusy = true;
    this.previewReveal = reveal;
    try {
      const body = await fileIo.readText(this.context.filesDir + '/profiles/' + profile.uid + '.yaml');
      const source = await parseConfigContentAsync(body);
      let text = body;
      if (kind === 'source') {
        if (!this.previewReveal) text = JSON.stringify(redactDesktopConfig(source), null, 2);
      } else if (kind === 'applied') {
        const applied = await queryDesktopAppliedProfile(this.context);
        if (applied.request === null || applied.profileId !== profile.uid) {
          text = L(this.lang, '当前内核宿主没有此配置的成功下发快照。', 'This core host has no successful downlink snapshot for this profile.');
        } else {
          text = JSON.stringify(this.previewReveal ? applied : redactDesktopConfig(applied), null, 2);
        }
      } else {
        const prepared = await previewDesktopProfile(this.context, profile.uid);
        if (prepared.request === null) throw new Error('DESKTOP_PREVIEW_EMPTY');
        if (kind === 'diff') {
          const candidate = prepared.request['config'] as Record<string, Object | undefined>;
          text = desktopConfigDiff(this.previewReveal ? source : redactDesktopConfig(source) as Record<string, Object | undefined>,
            this.previewReveal ? candidate : redactDesktopConfig(candidate) as Record<string, Object | undefined>);
        } else text = JSON.stringify(this.previewReveal ? prepared : redactDesktopConfig(prepared), null, 2);
      }
      if (epoch !== this.previewEpoch || !this.pageAlive || this.selectedUid !== profile.uid) return;
      this.previewUid = profile.uid; this.previewKind = kind;
      this.previewText = text.length > 200000 ? text.slice(0, 200000) + '\n…' : text;
    } catch (error) {
      if (epoch === this.previewEpoch) this.previewReveal = false;
      if (epoch === this.previewEpoch && this.pageAlive) this.notify('error', L(this.lang, '预览未能读取（内核不可用、内容过大或配置不合法），没有应用或修改配置。', 'Preview unavailable (core, size limit or invalid configuration). No configuration was applied or changed.') + errorReason(error, this.lang));
    } finally { if (epoch === this.previewEpoch) this.previewBusy = false; }
  }

  @Builder private yamlPreview(kind: string) {
    Column({ space: 8 }) {
      Row() {
        Text(kind === 'effective' ? L(this.lang, '生效配置检查', 'Effective configuration inspection') : L(this.lang, '原始配置（默认脱敏）', 'Source (redacted by default)'))
          .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text).layoutWeight(1)
        Button(this.previewShown(kind) ? L(this.lang, '隐藏', 'Hide') :
          this.previewBusy ? L(this.lang, '读取中…', 'Loading…') : L(this.lang, '查看', 'View'))
          .type(ButtonType.Normal).fontSize(this.fs(12)).height(32).backgroundColor(this.p().input).fontColor(this.p().accent)
          .enabled(!this.previewBusy && this.canOperate()).onClick((): void => {
            if (this.previewShown(kind)) this.clearPreview();
            else void this.openYamlPreview(kind);
          })
      }.width('100%')
      if (kind === 'effective') {
        Row({ space: 8 }) {
          Button(L(this.lang, '待应用配置', 'Prepared request')).fontSize(this.fs(12)).height(30).enabled(this.canOperate() && !this.previewBusy).onClick(() => { void this.openYamlPreview('effective'); })
          Button(L(this.lang, '与原文差异', 'Diff from source')).fontSize(this.fs(12)).height(30).enabled(this.canOperate() && !this.previewBusy).onClick(() => { void this.openYamlPreview('diff'); })
          Button(L(this.lang, '最近成功下发', 'Last applied request')).fontSize(this.fs(12)).height(30).enabled(this.canOperate() && !this.previewBusy).onClick(() => { void this.openYamlPreview('applied'); })
        }.width('100%')
      }
      Text(kind === 'effective' ? L(this.lang, '待应用预览复用真实加载构建器，包含安全策略与运行设置；最近成功下发不等于当前仍在运行，也不是 Go 内部规范化后的配置。差异按顶层字段比较。', 'Prepared request uses the real loader, including safety policy/runtime settings. Last successful downlink does not prove current execution and is not Go-internal normalized config. Diff compares top-level fields.')
        : L(this.lang, '默认显示脱敏 JSON；主动显示敏感内容后才查看原始 YAML。仅本机查看，不上传。', 'Redacted JSON by default; reveal sensitive content to view original YAML. Local display only, no upload.'))
        .fontSize(this.fs(11)).fontColor(this.p().muted)
      if (this.previewShown(kind)) {
        Scroll() {
          Text(this.previewText).fontFamily('monospace').fontSize(this.fs(12)).fontColor(this.p().text).width('100%')
        }.width('100%').height(240).backgroundColor(this.p().input).borderRadius(8).padding(8).scrollBar(BarState.Auto)
        Row({ space: 8 }) {
          Text((this.previewKind === 'applied' ? L(this.lang, '最近成功下发', 'Last applied request') : this.previewKind === 'diff' ? L(this.lang, '顶层字段差异', 'Top-level diff') : L(this.lang, '预览', 'Preview')) + L(this.lang, ' · 最多 20 万字符', ' · up to 200,000 characters')).fontSize(this.fs(11)).fontColor(this.p().muted).layoutWeight(1)
          Button(this.previewReveal ? L(this.lang, '隐藏敏感内容', 'Hide sensitive content') : L(this.lang, '显示敏感内容', 'Reveal sensitive content')).fontSize(this.fs(11)).height(28).enabled(this.canOperate() && !this.previewBusy).onClick(() => { void this.revealPreview(this.previewKind); })
        }.width('100%')
      }
    }.width('100%').padding(13).backgroundColor(this.p().surface).borderRadius(12).alignItems(HorizontalAlign.Start)
  }

  @Builder private workspaceTab(key: string, title: string) {
    Button(title).type(ButtonType.Normal).height(32).fontSize(this.fs(12)).layoutWeight(1)
      .borderRadius(6).fontColor(this.inspectorTab === key ? this.p().accent : this.p().secondary)
      .backgroundColor(this.inspectorTab === key ? this.p().surface : Color.Transparent)
      .onClick((): void => { this.clearPreview(); this.previewReveal = false; this.inspectorTab = key; })
  }

  @Builder private inspector() {
    Column({ space: 12 }) {
      if (this.selectedProfile() !== undefined) {
        this.inspectorHeader(this.selectedProfile() as Profile)
        Row({ space: 4 }) {
          this.workspaceTab('source', L(this.lang, '原始配置', 'Source'))
          this.workspaceTab('override', L(this.lang, '本地覆写', 'Overrides'))
          this.workspaceTab('effective', L(this.lang, '生效预览', 'Effective preview'))
        }.width('100%').padding(4).backgroundColor(this.p().input).borderRadius(8)
        if (this.editingUid === this.selectedUid) {
          this.editCard(this.selectedProfile() as Profile)
        } else if (this.inspectorTab === 'source') {
          Column({ space: 10 }) {
            this.factLine(L(this.lang, '订阅用量', 'Subscription usage'), this.quotaSummary(this.selectedProfile() as Profile))
            if (this.isRemote(this.selectedProfile() as Profile)) {
              if ((this.selectedProfile() as Profile).extra !== undefined) {
                this.factLine(L(this.lang, '上行 / 下行', 'Up / down'), this.quotaBreakdown(this.selectedProfile() as Profile))
                this.factLine(L(this.lang, '剩余流量', 'Remaining'), this.quotaRemainingText(this.selectedProfile() as Profile))
              }
              this.factLine(L(this.lang, '套餐到期', 'Expiry'), this.quotaExpireText(this.selectedProfile() as Profile))
              this.factLine(L(this.lang, '用量来源', 'Usage origin'), (this.selectedProfile() as Profile).extra !== undefined ? L(this.lang, '仓库 extra（订阅响应返回的 Subscription-Userinfo）', 'Repository extra (Subscription-Userinfo returned by the subscription response)') : L(this.lang, '未接入/未知：仓库 extra 为空，不展示推测数值', 'Unavailable / unknown: repository extra is empty; no estimated values shown'))
            }
          }.width('100%').padding(13).backgroundColor(this.p().surface).border({ width: 1, color: this.p().border }).borderRadius(12).alignItems(HorizontalAlign.Start)
          this.sourceCard(this.selectedProfile() as Profile)
          if ((this.selectedProfile() as Profile).type === ProfileType.Local) {
            Button(L(this.lang, '编辑本地 YAML', 'Edit local YAML')).fontSize(this.fs(13)).height(34).type(ButtonType.Normal).fontColor(this.p().accent).backgroundColor(this.p().input).borderRadius(8)
              .enabled(this.canOperate() && !this.draftVisible).onClick(() => { void this.editLocalSource(); })
          }
          this.yamlPreview('source')
        } else if (this.inspectorTab === 'override') {
          this.overridesCard(this.selectedProfile() as Profile)
          this.parameterDraftPanel()
          this.ruleDraftPanel()
        } else {
          this.ruleDraftPanel()
          this.yamlPreview('effective')
          this.rulesCard(this.selectedProfile() as Profile)
        }
        if (this.deleteBlockReason(this.selectedProfile() as Profile).length > 0) {
          Text(L(this.lang, '删除保护：', 'Deletion protection: ') + this.deleteBlockReason(this.selectedProfile() as Profile)).fontSize(this.fs(11)).fontColor(this.p().warning).backgroundColor(this.p().warningSoft).padding(9).borderRadius(8).width('100%')
        }
      } else {
        Column({ space: 8 }) {
          Text(L(this.lang, '未选择配置', 'No profile selected')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
          Text(L(this.lang, '导入配置或从列表选择一项后，这里会读取仓库元数据与真实 YAML 摘要。', 'Import a profile or select one from the list to inspect repository metadata and the actual YAML summary.')).fontSize(this.fs(12)).fontColor(this.p().secondary).lineHeight(Math.round(19 * this.fontScale))
        }.width('100%').padding({ top: 28, bottom: 28, left: 14, right: 14 }).backgroundColor(this.p().surface).border({ width: 1, color: this.p().border }).borderRadius(12).alignItems(HorizontalAlign.Center)
      }
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder private feedbackBanner() {
    Row({ space: 9 }) {
      Text() {
        Span(this.feedbackLabel()).fontWeight(FontWeight.Bold)
        Span('  ' + this.feedback.text)
      }.fontSize(this.fs(12)).fontColor(this.feedbackFg()).layoutWeight(1).lineHeight(Math.round(18 * this.fontScale))
      Button() {
        Text('×').fontSize(this.fs(19)).fontColor(this.feedbackFg()).fontWeight(FontWeight.Medium)
      }.type(ButtonType.Normal).width(28).height(28).padding(0).borderRadius(6).backgroundColor(Color.Transparent)
        .accessibilityText(L(this.lang, '关闭提示', 'Dismiss notice')).onClick(() => { this.notify('', ''); })
    }.width('100%').padding({ left: 12, right: 10, top: 9, bottom: 9 }).backgroundColor(this.feedbackBg()).borderRadius(9).alignItems(VerticalAlign.Center)
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        this.header()
        if (this.indexWarning.length > 0) {
          Row({ space: 8 }) {
            Text() {
              Span(L(this.lang, '仓库索引提示', 'Repository index notice')).fontWeight(FontWeight.Bold)
              Span('  ' + this.indexWarning)
            }.fontSize(this.fs(12)).fontColor(this.p().warning).layoutWeight(1).lineHeight(Math.round(18 * this.fontScale))
            Button() {
              Text('×').fontSize(this.fs(19)).fontColor(this.p().warning).fontWeight(FontWeight.Medium)
            }.type(ButtonType.Normal).width(28).height(28).padding(0).borderRadius(6).backgroundColor(Color.Transparent)
              .accessibilityText(L(this.lang, '关闭提示', 'Dismiss notice')).onClick(() => { this.indexWarning = ''; })
          }.width('100%').padding({ left: 12, right: 10, top: 9, bottom: 9 }).backgroundColor(this.p().warningSoft).borderRadius(9).alignItems(VerticalAlign.Center)
        }
        if (this.loaded && this.loadError.length > 0) {
          Row({ space: 8 }) {
            Text(L(this.lang, '刷新配置列表失败：', 'Could not refresh profiles: ') + this.loadError).fontSize(this.fs(12)).fontColor(this.p().danger).layoutWeight(1)
            Button(L(this.lang, '重试', 'Retry')).height(Math.round(30 * this.fontScale)).fontSize(this.fs(12)).fontColor(this.p().danger).backgroundColor(this.p().dangerSoft).type(ButtonType.Normal).borderRadius(7).enabled(this.busy.length === 0).onClick(() => { void this.manualRefresh(); })
          }.width('100%').padding(10).backgroundColor(this.p().dangerSoft).borderRadius(9).alignItems(VerticalAlign.Top)
        }
        if (this.feedback.text.length > 0) { this.feedbackBanner(); }
        if (this.busy.length > 0) {
          Row({ space: 9 }) {
            LoadingProgress().width(19).height(19).color(this.p().accent)
            Text(this.busyText()).fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(1).lineHeight(Math.round(18 * this.fontScale))
          }.width('100%').padding({ left: 12, right: 12, top: 9, bottom: 9 }).backgroundColor(this.p().surface).border({ width: 1, color: this.p().border }).borderRadius(9).alignItems(VerticalAlign.Center)
        }
        if (this.loading && !this.loaded) {
          Column({ space: 12 }) {
            LoadingProgress().width(30).height(30).color(this.p().accent)
            Text(L(this.lang, '正在读取仓库配置与磁盘状态…', 'Reading repository profiles and disk state…')).fontSize(this.fs(13)).fontColor(this.p().secondary)
          }.width('100%').constraintSize({ minHeight: 280 }).justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
        } else if (!this.loaded) {
          Column({ space: 10 }) {
            Text(L(this.lang, '无法读取配置仓库', 'Could not read the profile repository')).fontSize(this.fs(15)).fontWeight(FontWeight.Bold).fontColor(this.p().danger)
            Text(this.loadError.length > 0 ? this.loadError : L(this.lang, '未知错误，未取得仓库列表。', 'Unknown error; the repository list is unavailable.')).fontSize(this.fs(12)).fontColor(this.p().secondary).lineHeight(Math.round(19 * this.fontScale)).textAlign(TextAlign.Center)
            Button(L(this.lang, '重试读取', 'Retry')).height(Math.round(36 * this.fontScale)).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().accent).backgroundColor(this.p().accentSoft).type(ButtonType.Normal).borderRadius(8).padding({ left: 16, right: 16 }).enabled(this.busy.length === 0).onClick(() => { void this.retryLoad(); })
          }.width('100%').padding(22).backgroundColor(this.p().surface).border({ width: 1, color: this.p().border }).borderRadius(12).alignItems(HorizontalAlign.Center)
        } else {
          this.importPanel()
          if (this.profiles.length === 0) {
            Column({ space: 8 }) {
              Text(L(this.lang, '还没有配置', 'No profiles yet')).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
              Text(L(this.lang, '可以导入订阅、本地 YAML 文件或手动新建，原始订阅与自定义修改分别管理。', 'Import a subscription or YAML file, or create a profile. Local overrides stay separate.')).fontSize(this.fs(13)).fontColor(this.p().secondary)
            }.width('100%').padding(19).backgroundColor(this.p().surface).border({ width: 1, color: this.p().border }).borderRadius(12).alignItems(HorizontalAlign.Start)
          } else if (this.compact) {
            Column({ space: 12 }) {
              this.listCard()
              this.inspector()
            }.width('100%').alignItems(HorizontalAlign.Start)
          } else {
            Row({ space: 16 }) {
              Column() { this.listCard() }.layoutWeight(3)
              Column() { this.inspector() }.layoutWeight(7)
            }.width('100%').alignItems(VerticalAlign.Top)
          }
        }
      }.width('100%').constraintSize({ maxWidth: 1680 }).padding(this.compact ? 16 : 24).alignItems(HorizontalAlign.Start)
    }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring).backgroundColor(this.p().bg)
  }
}
