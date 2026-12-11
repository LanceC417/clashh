import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { Profile, ProfileType } from 'proxy_core';
import { convertShareLinks, isShareLinkPayload, ShareLinkResult } from './ShareLinkParser';
import {
  checkDownloadSize, inspectConfigContent, inspectSubscriptionUrl, parseContentLength, planIndexRecovery,
  RecoveredProfile
} from './ProfileInput';
import { sanitizeLogPayload } from './DiagSanitize';

export interface ProfileStoreData {
  profiles: Profile[];
  current: string;
}

const MAX_CONFIG_SIZE = 10 * 1024 * 1024;
/** 索引只存元数据，超过这个大小按损坏处理，避免损坏文件把内存撑爆。 */
const MAX_INDEX_FILE_SIZE = 1024 * 1024;

/**
 * 配置文件与元数据仓库。配置本体保存在 filesDir/profiles/{uid}.yaml，供 Go 内核直接读取。
 * 索引写入使用「临时文件 + fsync + rename」原子替换，并保留 index.json.bak：
 * 写一半崩溃时旧索引仍然可用，最坏情况也能从 profiles/*.yaml 重建最小索引。
 */
export class ProfileRepository {
  private context: common.Context;
  private profilesDir: string;
  private indexPath: string;
  private tempIndexPath: string;
  private backupIndexPath: string;
  private corruptIndexPath: string;
  /** 最近一次索引降级/恢复的说明，由页面取走后清空；正常时为空串。 */
  private lastIndexWarning: string = '';
  /** 记录上次提示过的恢复问题：重复损坏仍会写日志，但只向页面提示一次，避免反复弹 toast。 */
  private recoveryLogKey: string = '';

  constructor(context: common.Context) {
    this.context = context;
    this.profilesDir = `${context.filesDir}/profiles`;
    this.indexPath = `${this.profilesDir}/index.json`;
    this.tempIndexPath = `${this.profilesDir}/index.json.tmp`;
    this.backupIndexPath = `${this.profilesDir}/index.json.bak`;
    this.corruptIndexPath = `${this.profilesDir}/index.json.corrupt`;
  }

  /** 取走一次索引降级提示（页面用来提示用户，不重复弹出）。 */
  takeIndexWarning(): string {
    const warning = this.lastIndexWarning;
    this.lastIndexWarning = '';
    return warning;
  }

  async list(): Promise<ProfileStoreData> {
    await this.ensureDirectory();
    const indexText = await this.readTextIfExists(this.indexPath, MAX_INDEX_FILE_SIZE);
    const backupText = await this.readTextIfExists(this.backupIndexPath, MAX_INDEX_FILE_SIZE);
    const fileNames = await this.listProfileFileNames();
    const plan = planIndexRecovery(indexText, backupText, fileNames);

    if (plan.action === 'use-index') {
      const store = JSON.parse(indexText ?? '') as ProfileStoreData;
      // 旧版本允许“有配置但没有当前配置”，这会让首页和代理页看起来像导入失败。
      // 自动选择第一个有效配置，同时修复已被删除的 current 指针。
      if (this.fixCurrent(store)) {
        await this.saveIndex(store);
      }
      return store;
    }

    if (plan.action === 'empty' && indexText === undefined && backupText === undefined) {
      // 全新安装：没有索引也没有备份，属于正常空库，不打警告也不创建文件。
      return { profiles: [], current: '' };
    }

    this.logRecovery(plan.action, plan.reason);
    if (plan.action === 'empty') {
      // 索引损坏且无可恢复的配置文件：保留现场，绝不清空 profiles 目录。
      await this.quarantineIndex();
      return { profiles: [], current: '' };
    }

    await this.quarantineIndex();
    let store: ProfileStoreData;
    if (plan.action === 'restore-backup') {
      store = JSON.parse(backupText ?? '') as ProfileStoreData;
    } else {
      store = this.buildStoreFromRecovered(plan.profiles);
    }
    this.fixCurrent(store);
    await this.saveIndex(store);
    return store;
  }

  async importFromUrl(url: string, allowInsecureHttp: boolean = false): Promise<Profile> {
    this.ensureSubscriptionUrl(url, allowInsecureHttp);
    const content = await this.download(url);
    const uid = this.newUid();
    const profile: Profile = {
      uid,
      type: ProfileType.Remote,
      name: this.nameFromUrl(url),
      file: `${uid}.yaml`,
      url,
      updated: Date.now()
    };
    await this.saveNewProfile(profile, content);
    return profile;
  }

  /**
   * 从分享链接导入（ss / vmess / vless / trojan / hysteria2 / tuic）。
   * 链接本身不含订阅地址，转换出的 YAML 按本地配置保存。
   * 任何一条链接无效都会整体失败，不写入半份配置。
   */
  async importFromShareLinks(raw: string): Promise<Profile> {
    const result: ShareLinkResult = convertShareLinks(raw);
    const uid = this.newUid();
    const profile: Profile = {
      uid,
      type: ProfileType.Local,
      name: this.nameFromShareLinks(result),
      file: `${uid}.yaml`,
      desc: `分享链接导入 · ${result.count} 个节点`,
      updated: Date.now()
    };
    await this.saveNewProfile(profile, result.yaml);
    return profile;
  }

  async importFromFile(uri: string): Promise<Profile> {
    await this.ensureDirectory();
    // 先读取现有索引，再写入新的 YAML。顺序反过来的话，list() 会在索引尚未写入时
    // 把刚复制进来的文件当成“孤立配置”重建索引，导致同一 uid 出现两条记录。
    const store = await this.list();
    const uid = this.newUid();
    const destination = this.profilePath(uid);
    let source: fileIo.File | undefined = undefined;
    try {
      source = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
      // 先看源文件大小再复制，避免把超大文件完整拷进沙箱后才报错。
      const sourceStat = await fileIo.stat(source.fd);
      if (sourceStat.size > MAX_CONFIG_SIZE) {
        throw new Error('配置文件不能超过 10 MB');
      }
      await fileIo.copyFile(source.fd, destination);
    } catch (error) {
      throw new Error('读取配置文件失败: ' + (error as Error).message);
    } finally {
      if (source) {
        await this.closeFile(source);
      }
    }

    try {
      const content = await fileIo.readText(destination);
      const normalized = this.normalizeSubscription(content);
      if (normalized !== content) {
        await this.writeText(destination, normalized);
      }
      const profile: Profile = {
        uid,
        type: ProfileType.Local,
        name: this.nameFromUri(uri),
        file: `${uid}.yaml`,
        updated: Date.now()
      };
      store.profiles.push(profile);
      if (store.current.length === 0) {
        store.current = profile.uid;
      }
      await this.saveIndex(store);
      return profile;
    } catch (error) {
      if (await this.exists(destination)) {
        try {
          await fileIo.unlink(destination);
        } catch (unlinkError) {
          console.warn('[ProfileRepository] 清理无效配置失败: ' + (unlinkError as Error).message);
        }
      }
      throw new Error((error as Error).message);
    }
  }

  async update(profile: Profile, allowInsecureHttp: boolean = false): Promise<Profile> {
    if (profile.type !== ProfileType.Remote || !profile.url) {
      throw new Error('本地配置不支持在线更新');
    }
    // 已确认使用 http 的旧配置在更新时仍需调用方再次确认，不做静默降级。
    this.ensureSubscriptionUrl(profile.url, allowInsecureHttp);
    const content = await this.download(profile.url);
    await this.writeText(this.profilePath(profile.uid), content);
    const updated: Profile = {
      uid: profile.uid,
      type: profile.type,
      name: profile.name,
      desc: profile.desc,
      file: profile.file,
      url: profile.url,
      updated: Date.now(),
      extra: profile.extra,
      proxySelected: profile.proxySelected
    };
    const store = await this.list();
    store.profiles = store.profiles.map((item: Profile) => item.uid === profile.uid ? updated : item);
    await this.saveIndex(store);
    return updated;
  }

  async setCurrent(uid: string): Promise<void> {
    const store = await this.list();
    if (!store.profiles.some((profile: Profile) => profile.uid === uid)) {
      throw new Error('配置不存在');
    }
    store.current = uid;
    await this.saveIndex(store);
  }

  /** 编辑配置元数据。远程配置可同时修改订阅地址，本地配置只修改名称与备注。 */
  async updateMetadata(uid: string, name: string, url: string, desc: string,
    allowInsecureHttp: boolean = false): Promise<Profile> {
    const normalizedName = name.trim();
    const normalizedUrl = url.trim();
    const normalizedDesc = desc.trim();
    if (normalizedName.length === 0) {
      throw new Error('配置名称不能为空');
    }
    if (normalizedName.length > 80) {
      throw new Error('配置名称不能超过 80 个字符');
    }
    if (normalizedDesc.length > 500) {
      throw new Error('备注不能超过 500 个字符');
    }

    const store = await this.list();
    const profile = store.profiles.find((item: Profile) => item.uid === uid);
    if (!profile) {
      throw new Error('配置不存在');
    }
    if (profile.type === ProfileType.Remote) {
      this.ensureSubscriptionUrl(normalizedUrl, allowInsecureHttp);
    }

    const updated: Profile = {
      uid: profile.uid,
      type: profile.type,
      name: normalizedName,
      desc: normalizedDesc.length > 0 ? normalizedDesc : undefined,
      file: profile.file,
      url: profile.type === ProfileType.Remote ? normalizedUrl : profile.url,
      updated: profile.updated,
      extra: profile.extra,
      proxySelected: profile.proxySelected
    };
    store.profiles = store.profiles.map((item: Profile) => item.uid === uid ? updated : item);
    await this.saveIndex(store);
    return updated;
  }

  /** 保存某个配置中代理组的节点选择，防止重载配置时回到默认节点。 */
  async setProxySelection(uid: string, groupName: string, proxyName: string): Promise<void> {
    const store = await this.list();
    const profile = store.profiles.find((item: Profile) => item.uid === uid);
    if (!profile) {
      throw new Error('配置不存在');
    }
    const selected: Record<string, string> = profile.proxySelected ?? {};
    selected[groupName] = proxyName;
    profile.proxySelected = selected;
    await this.saveIndex(store);
  }

  async delete(profile: Profile): Promise<void> {
    const store = await this.list();
    store.profiles = store.profiles.filter((item: Profile) => item.uid !== profile.uid);
    if (store.current === profile.uid) {
      store.current = store.profiles.length > 0 ? store.profiles[0].uid : '';
    }
    // 先保存索引再删文件：中途崩溃最多留下一个孤立 yaml，不会出现“索引里有、文件没了”。
    await this.saveIndex(store);
    const path = this.profilePath(profile.uid);
    if (await this.exists(path)) {
      try {
        await fileIo.unlink(path);
      } catch (error) {
        console.warn('[ProfileRepository] 删除配置文件失败: ' + (error as Error).message);
      }
    }
  }

  private async saveNewProfile(profile: Profile, content: string): Promise<void> {
    await this.ensureDirectory();
    // 同样先读索引再写 YAML：避免 list() 把尚未登记的新文件当成孤立配置重建索引。
    const store = await this.list();
    await this.writeText(this.profilePath(profile.uid), content);
    store.profiles.push(profile);
    if (store.current.length === 0) {
      store.current = profile.uid;
    }
    await this.saveIndex(store);
  }

  /**
   * 下载订阅：默认 HTTPS；流式接收并按 Content-Length / 已收字节数双重限额，
   * 不把完整响应读进内存后再判断大小；错误信息不包含带凭据或 token 的 URL。
   */
  private async download(url: string): Promise<string> {
    const request = http.createHttp();
    const chunks: ArrayBuffer[] = [];
    let receivedBytes = 0;
    let sizeProblem = '';
    let content = '';
    try {
      request.on('headersReceive', (header: Object) => {
        if (sizeProblem.length > 0) {
          return;
        }
        const verdict = checkDownloadSize(parseContentLength(header), 0, MAX_CONFIG_SIZE);
        if (verdict.exceeded) {
          sizeProblem = verdict.reason;
          request.destroy();
        }
      });
      request.on('dataReceive', (chunk: ArrayBuffer) => {
        if (sizeProblem.length > 0) {
          return;
        }
        receivedBytes += chunk.byteLength;
        const verdict = checkDownloadSize(-1, receivedBytes, MAX_CONFIG_SIZE);
        if (verdict.exceeded) {
          sizeProblem = verdict.reason;
          request.destroy();
          return;
        }
        chunks.push(chunk);
      });
      const responseCode = await request.requestInStream(url, {
        method: http.RequestMethod.GET,
        connectTimeout: 15000,
        readTimeout: 30000,
        usingCache: false,
        header: { 'User-Agent': 'ClashH/0.2.0' }
      });
      if (sizeProblem.length > 0) {
        throw new Error(sizeProblem);
      }
      if (responseCode < 200 || responseCode >= 300) {
        throw new Error('服务器返回 HTTP ' + responseCode);
      }
      content = this.decodeChunks(chunks);
    } catch (error) {
      if (sizeProblem.length > 0) {
        throw new Error(sizeProblem);
      }
      const detail = this.safeErrorMessage(error);
      console.error('[ProfileRepository] 订阅下载失败: ' + detail);
      throw new Error('下载配置失败: ' + detail);
    } finally {
      request.destroy();
    }
    // 网络与大小限制都通过后再做配置语义校验：内容不合格时直接提示内容问题，
    // 不会被“下载配置失败”前缀掩盖，也避免把校验错误当成网络错误记日志。
    return this.normalizeSubscription(content);
  }

  private decodeChunks(chunks: ArrayBuffer[]): string {
    let total = 0;
    for (let i = 0; i < chunks.length; i++) {
      total += chunks[i].byteLength;
    }
    const merged = new Uint8Array(total);
    let offset = 0;
    for (let i = 0; i < chunks.length; i++) {
      merged.set(new Uint8Array(chunks[i]), offset);
      offset += chunks[i].byteLength;
    }
    return util.TextDecoder.create('utf-8').decodeToString(merged);
  }

  /** 脱敏后的错误文本：URL 会被替换成 [url]，避免把 user:pass / query token 带进日志和界面。 */
  private safeErrorMessage(error: Object): string {
    const raw = (error as Error).message ?? '';
    const sanitized = sanitizeLogPayload(raw).trim();
    return sanitized.length > 0 ? sanitized : '网络请求失败，请检查网络或订阅地址';
  }

  /** 订阅正文可能是 Clash YAML，也可能是（base64 编码的）分享链接列表，后者先转成 YAML。 */
  private normalizeSubscription(content: string): string {
    if (content.length === 0) {
      throw new Error('配置内容为空');
    }
    if (content.length > MAX_CONFIG_SIZE) {
      throw new Error('配置文件不能超过 10 MB');
    }
    if (isShareLinkPayload(content)) {
      return convertShareLinks(content).yaml;
    }
    this.validateConfigContent(content);
    return content;
  }

  /** 解析真实 YAML 结构，不再用字符串包含判断；空壳/注释掉的假关键字都会被拒绝。 */
  private validateConfigContent(content: string): void {
    if (content.length === 0) {
      throw new Error('配置内容为空');
    }
    if (content.length > MAX_CONFIG_SIZE) {
      throw new Error('配置文件不能超过 10 MB');
    }
    const check = inspectConfigContent(content);
    if (!check.valid) {
      throw new Error('文件不是有效的 Clash/Mihomo YAML 配置：' + check.reason);
    }
  }

  private ensureSubscriptionUrl(url: string, allowInsecureHttp: boolean): void {
    const info = inspectSubscriptionUrl(url, allowInsecureHttp);
    if (!info.valid) {
      throw new Error(info.reason);
    }
  }

  private async ensureDirectory(): Promise<void> {
    if (!(await this.exists(this.profilesDir))) {
      try {
        await fileIo.mkdir(this.profilesDir, true);
      } catch (error) {
        if (!(await this.exists(this.profilesDir))) {
          throw new Error('创建配置目录失败: ' + (error as Error).message);
        }
      }
    }
  }

  /**
   * 原子保存索引：先写同目录临时文件并 fsync，再备份旧索引为 index.json.bak，
   * 最后 rename 覆盖。任何一步失败都不会破坏现有 index.json。
   */
  private async saveIndex(store: ProfileStoreData): Promise<void> {
    const content = JSON.stringify(store);
    try {
      await this.writeText(this.tempIndexPath, content, true);
      if (await this.exists(this.indexPath)) {
        try {
          await fileIo.copyFile(this.indexPath, this.backupIndexPath);
        } catch (backupError) {
          // 备份失败不阻断保存：旧索引还在，下次成功保存会重新生成备份。
          console.warn('[ProfileRepository] 备份配置索引失败: ' + (backupError as Error).message);
        }
      }
      try {
        await fileIo.rename(this.tempIndexPath, this.indexPath);
      } catch (renameError) {
        // 个别文件系统不允许 rename 覆盖已有文件：退回“先删旧文件再改名”。
        // 这个短暂窗口内崩溃会丢主索引，但 index.json.bak 仍在，下次启动自动恢复。
        const code = (renameError as BusinessError).code;
        if (code !== 13900015) {
          throw renameError as Error;
        }
        if (await this.exists(this.indexPath)) {
          await fileIo.unlink(this.indexPath);
        }
        await fileIo.rename(this.tempIndexPath, this.indexPath);
      }
    } catch (error) {
      console.error('[ProfileRepository] 保存配置索引失败: ' + (error as Error).message);
      await this.removeQuietly(this.tempIndexPath);
      throw new Error('保存配置索引失败，请重试');
    }
  }

  /** 只允许 rename 成功后写入完成；requiredSync=true 时在关闭前 fsync。 */
  private async writeText(path: string, content: string, requiredSync: boolean = false): Promise<void> {
    let file: fileIo.File | undefined = undefined;
    try {
      file = await fileIo.open(path,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      await fileIo.write(file.fd, content);
      if (requiredSync) {
        await fileIo.fsync(file.fd);
      }
    } catch (error) {
      throw new Error('写入配置失败: ' + (error as Error).message);
    } finally {
      if (file) {
        await this.closeFile(file);
      }
    }
  }

  private async readTextIfExists(path: string, maxSize: number): Promise<string | undefined> {
    if (!(await this.exists(path))) {
      return undefined;
    }
    try {
      const stat = await fileIo.stat(path);
      if (stat.size > maxSize) {
        console.warn('[ProfileRepository] 索引文件异常过大，按损坏处理: ' + path);
        return '';
      }
      return await fileIo.readText(path);
    } catch (error) {
      // 读失败与“文件不存在”必须区分：返回空串按损坏处理，让 list() 走备份恢复/重建，
      // 而不是误判为全新空库（那样既不会清空数据，也不会尝试恢复用户配置）。
      console.warn('[ProfileRepository] 读取索引文件失败，按损坏处理: ' + (error as Error).message);
      return '';
    }
  }

  private async listProfileFileNames(): Promise<string[]> {
    try {
      return await fileIo.listFile(this.profilesDir);
    } catch (error) {
      console.warn('[ProfileRepository] 列出配置文件失败: ' + (error as Error).message);
      return [];
    }
  }

  /** 把损坏的索引移到 index.json.corrupt 留作现场，配置文件本身不动。 */
  private async quarantineIndex(): Promise<void> {
    try {
      if (!(await this.exists(this.indexPath))) {
        return;
      }
      await this.removeQuietly(this.corruptIndexPath);
      await fileIo.rename(this.indexPath, this.corruptIndexPath);
      console.warn('[ProfileRepository] 损坏的配置索引已保留为 index.json.corrupt，配置文件未删除');
    } catch (error) {
      console.warn('[ProfileRepository] 隔离损坏索引失败: ' + (error as Error).message);
    }
  }

  private async removeQuietly(path: string): Promise<void> {
    try {
      if (await this.exists(path)) {
        await fileIo.unlink(path);
      }
    } catch (error) {
      console.warn('[ProfileRepository] 清理文件失败: ' + (error as Error).message);
    }
  }

  private logRecovery(action: string, message: string): void {
    // 每次读取到损坏都落一条日志（便于排查反复损坏/文件缺失），但同类提示只向页面抛一次，避免连续弹 toast。
    console.warn('[ProfileRepository] ' + message);
    const key = action + '|' + message;
    if (this.recoveryLogKey !== key) {
      this.recoveryLogKey = key;
      this.lastIndexWarning = message;
    }
  }

  private buildStoreFromRecovered(recovered: RecoveredProfile[]): ProfileStoreData {
    const profiles: Profile[] = [];
    for (let i = 0; i < recovered.length; i++) {
      const item = recovered[i];
      profiles.push({
        uid: item.uid,
        type: ProfileType.Local,
        name: `恢复的配置 ${i + 1}`,
        file: item.file,
        updated: 0
      });
    }
    return {
      profiles: profiles,
      current: profiles.length > 0 ? profiles[0].uid : ''
    };
  }

  private fixCurrent(store: ProfileStoreData): boolean {
    if (store.profiles.length > 0 &&
      !store.profiles.some((profile: Profile) => profile.uid === store.current)) {
      store.current = store.profiles[0].uid;
      return true;
    }
    return false;
  }

  private async exists(path: string): Promise<boolean> {
    try {
      return await fileIo.access(path);
    } catch (error) {
      return false;
    }
  }

  private async closeFile(file: fileIo.File): Promise<void> {
    try {
      await fileIo.close(file);
    } catch (error) {
      console.warn('[ProfileRepository] 关闭文件失败: ' + (error as Error).message);
    }
  }

  private profilePath(uid: string): string {
    return `${this.profilesDir}/${uid}.yaml`;
  }

  private newUid(): string {
    return `${Date.now()}-${Math.floor(Math.random() * 1000000)}`;
  }

  /** 名称只取可信、无凭据的主机标识，绝不用整条 URL 或可能含路径的字符串。 */
  private nameFromUrl(url: string): string {
    const info = inspectSubscriptionUrl(url, true);
    return info.host.length > 0 ? info.host : '远程配置';
  }

  private nameFromShareLinks(result: ShareLinkResult): string {
    if (result.count === 1 && result.firstName.length > 0) {
      return result.firstName;
    }
    return result.firstName.length > 0 ? `${result.firstName} 等 ${result.count} 个节点` : '分享链接配置';
  }

  private nameFromUri(uri: string): string {
    const encoded = uri.substring(uri.lastIndexOf('/') + 1);
    try {
      const decoded = decodeURIComponent(encoded);
      return decoded.length > 0 ? decoded : '本地配置';
    } catch (error) {
      return encoded.length > 0 ? encoded : '本地配置';
    }
  }
}
