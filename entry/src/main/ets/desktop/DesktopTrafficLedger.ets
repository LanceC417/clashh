// DesktopTrafficLedger：仅记录本机 ClashH 内核已接管流量的桌面持久化小时账本。
// 总量权威来自 QueryConnections 的 uploadTotal/downloadTotal；按实际出口的字节只来自
// 逐连接累计值增量（GetRequestList 终值 + 活跃快照）。无法确认的差额保留在残差中，
// 不向节点/应用/配置分摊猜测。应用归因未接入，不做猜测。
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import {
  ClashClient,
  ClashClientState,
  ConnectionInfo,
  FlowSample,
  RpcMethod,
  TRAFFIC_UNKNOWN_EGRESS,
  flowSampleFromConnection,
  trafficEgressOf
} from 'proxy_core';
import { desktopCore, DesktopCoreSnapshot } from './DesktopCoreService';
import { errorText } from './DesktopKit';
import {
  DESKTOP_TRAFFIC_DB_SCHEMA_VERSION,
  DesktopTrafficStore,
  TRAFFIC_BYTE_LIMIT,
  TRAFFIC_GRANULARITY_DAILY,
  TRAFFIC_GRANULARITY_HOURLY,
  TrafficStoreBucketRow,
  TrafficStoreCommit,
  TrafficStoreEgressRow,
  TrafficStoreIncremental,
  TrafficStoreNameRow,
  TrafficStoreProfileRow,
  TrafficStoreSampleRow,
  TrafficStoreStateRow,
  TrafficStoreSnapshot
} from './DesktopTrafficStore';

export const DESKTOP_TRAFFIC_LEDGER_VERSION: number = 2;
export const TRAFFIC_EXPORT_FORMAT: string = 'ClashH-desktop-traffic-v2';
const LEGACY_EGRESS_PREFIX: string = 'legacy-v1:';
const PROFILE_NODE_PREFIX: string = 'profile-node-v2:';
const LEGACY_TRAFFIC_FORMAT: string = 'ClashH-desktop-traffic-v1';
export const TRAFFIC_HOUR_RETENTION_DAYS: number = 90;
export const TRAFFIC_HOUR_MS: number = 3600000;
/** 与 RDB 写入校验共用的单桶/单项落盘额度（4 PiB）；达到后饱和并显式告警，不写不安全整数。 */
export const TRAFFIC_MAX_BUCKET_BYTES: number = TRAFFIC_BYTE_LIMIT;
/** 内核原始节点名的可接受上限；超长不截断、不改写为其它节点。 */
export const TRAFFIC_MAX_EGRESS_NAME_LENGTH: number = 8192;
/** 组合归因键（含 profile-node-v2: 前缀、配置 ID 长度与分隔符）的存储上限。 */
export const TRAFFIC_MAX_EGRESS_KEY_LENGTH: number = 16384;
export const TRAFFIC_MAX_PROFILE_NAME_LENGTH: number = 4096;
export const TRAFFIC_ERROR_BYTE_QUOTA: string = 'TRAFFIC_BYTE_QUOTA_REACHED';
export const TRAFFIC_ERROR_NODE_KEY_REJECTED: string = 'TRAFFIC_NODE_KEY_REJECTED';
const MAX_SAFE_COUNT: number = 9007199254740991;
/** 导入文件上限：先 fstat 拒绝超大文件，再按固定块读取，避免把选择器来源读成无界内存。 */
export const TRAFFIC_IMPORT_MAX_BYTES: number = 8 * 1024 * 1024;
const TRAFFIC_DAY_MS: number = 86400000;
const LEDGER_FILE_NAME: string = 'desktop_traffic_ledger.json';
const PERSIST_INTERVAL_MS: number = 5000;
const RPC_TIMEOUT_MS: number = 4000;

export interface TrafficBytePair {
  upload: number;
  download: number;
}

export interface TrafficProfileBucket {
  profileId: string;
  upload: number;
  download: number;
}

export interface TrafficEgressBucket {
  egress: string;
  upload: number;
  download: number;
}

/** start 为本地小时起点（hourly）或本地日起点（daily）。所有字节均为非负安全整数。 */
export interface TrafficBucket {
  start: number;
  upload: number;
  download: number;
  profiles: TrafficProfileBucket[];
  egress: TrafficEgressBucket[];
}

export interface DesktopTrafficDocument {
  v: number;
  anchorAt: number;
  lastSyncAt: number;
  hourly: TrafficBucket[];
  daily: TrafficBucket[];
  profileNames: Record<string, string>;
}

export interface DesktopTrafficExportEnvelope {
  format: string;
  exportedAt: number;
  ledger: DesktopTrafficDocument;
}

export interface DesktopTrafficState {
  loaded: boolean;
  loading: boolean;
  sampling: boolean;
  coreKind: string;
  corePhase: string;
  coreError: string;
  lastSampleError: string;
  historyError: string;
  storageError: string;
  storageNotice: string;
  doc: DesktopTrafficDocument;
  revision: number;
}

export interface TrafficRangeTotals {
  upload: number;
  download: number;
  profileUpload: number;
  profileDownload: number;
  egressUpload: number;
  egressDownload: number;
  profiles: TrafficProfileBucket[];
  egress: TrafficEgressBucket[];
}

/** 导入只替换本账本聚合数据，不修改内核或其它账本。 */
export interface TrafficImportResult {
  bucketCount: number;
  upload: number;
  download: number;
}

/**
 * DocumentViewPicker 返回的是系统文件授权 URI，不是普通文件路径；fileIo.readText(uri) 在真机
 * 会报 ENOENT。这里沿用备份还原已验证的 fd 读取方式，并限制文件大小与分块，严格按 UTF-8 解码。
 */
async function readSelectedTrafficJson(uri: string): Promise<string> {
  try {
    let bytes: Uint8Array | null = null;
    try {
      const file = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
      try {
        const stat = await fileIo.stat(file.fd);
        if (!Number.isInteger(stat.size) || stat.size <= 0) throw new Error('TRAFFIC_IMPORT_EMPTY_FILE');
        if (stat.size > TRAFFIC_IMPORT_MAX_BYTES) throw new Error('TRAFFIC_IMPORT_TOO_LARGE');
        bytes = new Uint8Array(stat.size);
        let offset: number = 0;
        while (offset < bytes.length) {
          const chunk = new ArrayBuffer(Math.min(256 * 1024, bytes.length - offset));
          try {
            const read: number = await fileIo.read(file.fd, chunk);
            if (read <= 0 || read > chunk.byteLength) throw new Error('TRAFFIC_IMPORT_READ_INCOMPLETE');
            bytes.set(new Uint8Array(chunk, 0, read), offset);
            offset += read;
          } finally {
            new Uint8Array(chunk).fill(0);
          }
        }
        return util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(bytes);
      } finally {
        await fileIo.close(file);
      }
    } finally {
      if (bytes !== null) bytes.fill(0);
    }
  } catch (error) {
    throw error as Error;
  }
}

export interface TrafficChartSlot {
  start: number;
  end: number;
  upload: number;
  download: number;
}

interface ConnectionsPayload {
  uploadTotal?: number;
  downloadTotal?: number;
  connections?: ConnectionInfo[];
}

export interface FlowObserved {
  upload: number;
  download: number;
  egress: string;
  active: boolean;
  startedAt: number;
  egressRejected: boolean;
}

/** 单方向归因闸门：只有累计确认容量覆盖已观测需求才接受；拒绝保留需求与容量，等待追平。 */
export interface TrafficAttributionGate {
  accepted: boolean;
  held: boolean;
  carry: number;
}

export function trafficAttributionGate(known: number, delta: number, wasHeld: boolean, carry: number): TrafficAttributionGate {
  const safeDelta: number = isBytes(delta) ? delta : 0;
  const prior: number = wasHeld && isBytes(carry) ? carry : 0;
  const capacity: number = wasHeld ? trafficAggregateAdd(prior, safeDelta) : safeDelta;
  if (isBytes(known) && known <= capacity) return { accepted: true, held: false, carry: 0 };
  return { accepted: false, held: true, carry: capacity };
}

interface FlowRecord {
  upload: number;
  download: number;
  egress: string;
}

export function trafficHourFloor(ms: number): number {
  const d: Date = new Date(ms);
  d.setMinutes(0, 0, 0);
  return d.getTime();
}

export function trafficDayFloor(ms: number): number {
  const d: Date = new Date(ms);
  d.setHours(0, 0, 0, 0);
  return d.getTime();
}

export function trafficFreshDocument(now: number): DesktopTrafficDocument {
  return { v: DESKTOP_TRAFFIC_LEDGER_VERSION, anchorAt: now, lastSyncAt: 0, hourly: [], daily: [], profileNames: {} };
}

function copyBucket(b: TrafficBucket): TrafficBucket {
  const profiles: TrafficProfileBucket[] = b.profiles.map((r: TrafficProfileBucket): TrafficProfileBucket => {
    return { profileId: r.profileId, upload: r.upload, download: r.download };
  });
  const egress: TrafficEgressBucket[] = b.egress.map((r: TrafficEgressBucket): TrafficEgressBucket => {
    return { egress: r.egress, upload: r.upload, download: r.download };
  });
  return { start: b.start, upload: b.upload, download: b.download, profiles: profiles, egress: egress };
}

export function trafficCloneDocument(doc: DesktopTrafficDocument): DesktopTrafficDocument {
  const names: Record<string, string> = {};
  for (const k of Object.keys(doc.profileNames)) names[k] = doc.profileNames[k];
  return {
    v: doc.v, anchorAt: doc.anchorAt, lastSyncAt: doc.lastSyncAt,
    hourly: doc.hourly.map((b: TrafficBucket): TrafficBucket => copyBucket(b)),
    daily: doc.daily.map((b: TrafficBucket): TrafficBucket => copyBucket(b)),
    profileNames: names
  };
}

function isBytes(v: number): boolean {
  return typeof v === 'number' && Number.isSafeInteger(v) && v >= 0;
}

// 仅对已验证的非负安全整数聚合；展示/范围合计到 MAX_SAFE_INTEGER 饱和，永不生成不安全整数。
function trafficAggregateAdd(a: number, b: number): number {
  if (!isBytes(a) || !isBytes(b)) return MAX_SAFE_COUNT;
  if (a >= MAX_SAFE_COUNT - b) return MAX_SAFE_COUNT;
  return a + b;
}

function isLedgerBytes(v: number): boolean {
  return isBytes(v) && v <= TRAFFIC_BYTE_LIMIT;
}

function isTimestamp(v: number): boolean {
  return typeof v === 'number' && Number.isSafeInteger(v) && v > 0;
}

function isZeroOrTimestamp(v: number): boolean {
  return typeof v === 'number' && Number.isSafeInteger(v) && v >= 0;
}

// profileNames 是普通记录；来自内核或导入的稳定 ID 不允许覆盖对象原型链。
function isPlainRecordKey(key: string): boolean {
  if (typeof key !== 'string' || key.length === 0 || key.length > 4096) return false;
  const blocked: string[] = ['__proto__', 'prototype', 'constructor', 'toString', 'valueOf', 'hasOwnProperty',
    'isPrototypeOf', 'propertyIsEnumerable', 'toLocaleString', '__defineGetter__', '__defineSetter__',
    '__lookupGetter__', '__lookupSetter__'];
  return !blocked.includes(key);
}

function validateBucket(raw: TrafficBucket, maxEgressLength: number = TRAFFIC_MAX_EGRESS_KEY_LENGTH): void {
  if (!raw || typeof raw.start !== 'number' || !isTimestamp(raw.start) ||
    !isLedgerBytes(raw.upload) || !isLedgerBytes(raw.download) || !Array.isArray(raw.profiles) || !Array.isArray(raw.egress)) {
    throw new Error('TRAFFIC_LEDGER_INVALID_BUCKET');
  }
  let profileUpload: number = 0;
  let profileDownload: number = 0;
  const profileIds: Set<string> = new Set<string>();
  for (const p of raw.profiles) {
    if (!p || typeof p.profileId !== 'string' || !isPlainRecordKey(p.profileId) || !isLedgerBytes(p.upload) || !isLedgerBytes(p.download)) {
      throw new Error('TRAFFIC_LEDGER_INVALID_PROFILE');
    }
    if (profileIds.has(p.profileId)) throw new Error('TRAFFIC_LEDGER_INVALID_PROFILE');
    profileIds.add(p.profileId);
    // 单项与总量均 <= 2^52，合法前缀和至多 2^53；超过总量立即拒绝，不让后续加法有溢出机会。
    profileUpload += p.upload;
    profileDownload += p.download;
    if (!Number.isSafeInteger(profileUpload) || !Number.isSafeInteger(profileDownload) ||
      profileUpload > raw.upload || profileDownload > raw.download) {
      throw new Error('TRAFFIC_LEDGER_INVALID_PROFILE');
    }
  }
  // 归因明细是总量的保守细分，绝不允许超过该桶的真实总量。
  let egressUpload: number = 0;
  let egressDownload: number = 0;
  const egressLabels: Set<string> = new Set<string>();
  for (const e of raw.egress) {
    if (!e || typeof e.egress !== 'string' || e.egress.length === 0 || e.egress.length > maxEgressLength ||
      e.egress === TRAFFIC_UNKNOWN_EGRESS || !isLedgerBytes(e.upload) || !isLedgerBytes(e.download)) {
      throw new Error('TRAFFIC_LEDGER_INVALID_EGRESS');
    }
    if (egressLabels.has(e.egress)) throw new Error('TRAFFIC_LEDGER_INVALID_EGRESS');
    egressLabels.add(e.egress);
    egressUpload += e.upload;
    egressDownload += e.download;
    if (!Number.isSafeInteger(egressUpload) || !Number.isSafeInteger(egressDownload) ||
      egressUpload > raw.upload || egressDownload > raw.download) {
      throw new Error('TRAFFIC_LEDGER_INVALID_EGRESS');
    }
  }
}

function validateDocument(parsed: DesktopTrafficDocument): DesktopTrafficDocument {
  if (!parsed || typeof parsed !== 'object' || (parsed.v !== 1 && parsed.v !== DESKTOP_TRAFFIC_LEDGER_VERSION) ||
    !isTimestamp(parsed.anchorAt) || !isZeroOrTimestamp(parsed.lastSyncAt) ||
    !Array.isArray(parsed.hourly) || !Array.isArray(parsed.daily)) {
    throw new Error('TRAFFIC_LEDGER_INVALID_HEADER');
  }
  const hourlyStarts: Set<number> = new Set<number>();
  const maxEgressLength: number = parsed.v === 1 ? TRAFFIC_MAX_EGRESS_NAME_LENGTH : TRAFFIC_MAX_EGRESS_KEY_LENGTH;
  for (const b of parsed.hourly) {
    validateBucket(b, maxEgressLength);
    if (hourlyStarts.has(b.start)) throw new Error('TRAFFIC_LEDGER_INVALID_BUCKET');
    hourlyStarts.add(b.start);
  }
  const dailyStarts: Set<number> = new Set<number>();
  const hourlyDays: Set<number> = new Set<number>();
  for (const b of parsed.hourly) hourlyDays.add(trafficDayFloor(b.start));
  for (const b of parsed.daily) {
    validateBucket(b, maxEgressLength);
    if (dailyStarts.has(b.start) || hourlyDays.has(b.start)) throw new Error('TRAFFIC_LEDGER_INVALID_BUCKET');
    dailyStarts.add(b.start);
  }
  const names: Record<string, string> = {};
  if (parsed.profileNames !== undefined && parsed.profileNames !== null) {
    if (typeof parsed.profileNames !== 'object' || Array.isArray(parsed.profileNames)) {
      throw new Error('TRAFFIC_LEDGER_INVALID_NAMES');
    }
    for (const k of Object.keys(parsed.profileNames)) {
      const v: string = parsed.profileNames[k];
      if (!isPlainRecordKey(k) || typeof v !== 'string' || v.length > 4096) {
        throw new Error('TRAFFIC_LEDGER_INVALID_NAMES');
      }
      names[k] = v;
    }
  }
  return {
    v: parsed.v, anchorAt: parsed.anchorAt, lastSyncAt: parsed.lastSyncAt,
    hourly: parsed.hourly, daily: parsed.daily, profileNames: names
  };
}

/** v1 没有保存原始连接链，不能从策略组名反推真实叶子。保留原始标签和全部已计量字节，
 * 仅隔离历史归因数据；总量/配置时序不变，导出仍携带旧标签。重复载入 v2 不会重复迁移。 */
function migrateEgressAttribution(parsed: DesktopTrafficDocument): DesktopTrafficDocument {
  const valid = validateDocument(parsed);
  if (valid.v === DESKTOP_TRAFFIC_LEDGER_VERSION) return valid;
  const next = trafficCloneDocument(valid);
  const migrate = (bucket: TrafficBucket): void => {
    bucket.egress = bucket.egress.map((row: TrafficEgressBucket): TrafficEgressBucket => {
      return { egress: LEGACY_EGRESS_PREFIX + row.egress, upload: row.upload, download: row.download };
    });
  };
  next.hourly.forEach(migrate);
  next.daily.forEach(migrate);
  next.v = DESKTOP_TRAFFIC_LEDGER_VERSION;
  return validateDocument(next);
}

// 以下辅助函数只累加经校验且有界的整数字节；无法确认的流量不传给明细累加器。
// 小时滚入日桶时总量与明细都受同一 2^52 额度约束：额度不足只丢超出部分并返回告警，
// 已确认明细仍按各行原键累计，不挪给其它节点，也绝不产生超过总量的明细或非安全整数。
function mergeRolledBucket(target: TrafficBucket, src: TrafficBucket): boolean {
  let lost: boolean = false;
  if (target.upload > TRAFFIC_BYTE_LIMIT - src.upload) lost = true;
  if (target.download > TRAFFIC_BYTE_LIMIT - src.download) lost = true;
  target.upload = Math.min(TRAFFIC_BYTE_LIMIT, target.upload + src.upload);
  target.download = Math.min(TRAFFIC_BYTE_LIMIT, target.download + src.download);
  let profileUpload: number = 0;
  let profileDownload: number = 0;
  for (const p of target.profiles) { profileUpload += p.upload; profileDownload += p.download; }
  for (const p of src.profiles) {
    const up: number = Math.min(p.upload, Math.max(0, target.upload - profileUpload));
    const down: number = Math.min(p.download, Math.max(0, target.download - profileDownload));
    if (up < p.upload || down < p.download) lost = true;
    if (up > 0 || down > 0) addProfileBytes(target, p.profileId, up, down);
    profileUpload += up;
    profileDownload += down;
  }
  let egressUpload: number = 0;
  let egressDownload: number = 0;
  for (const e of target.egress) { egressUpload += e.upload; egressDownload += e.download; }
  for (const e of src.egress) {
    const up: number = Math.min(e.upload, Math.max(0, target.upload - egressUpload));
    const down: number = Math.min(e.download, Math.max(0, target.download - egressDownload));
    if (up < e.upload || down < e.download) lost = true;
    if (up > 0 || down > 0) addEgressBytes(target, e.egress, up, down);
    egressUpload += up;
    egressDownload += down;
  }
  return lost;
}

function addProfileBytes(bucket: TrafficBucket, profileId: string, upload: number, download: number): void {
  if (upload === 0 && download === 0) return;
  for (let i = 0; i < bucket.profiles.length; i++) {
    const row: TrafficProfileBucket = bucket.profiles[i];
    if (row.profileId === profileId) {
      row.upload += upload;
      row.download += download;
      return;
    }
  }
  bucket.profiles.push({ profileId: profileId, upload: upload, download: download });
}

function addEgressBytes(bucket: TrafficBucket, egress: string, upload: number, download: number): void {
  if (upload === 0 && download === 0) return;
  for (let i = 0; i < bucket.egress.length; i++) {
    const row: TrafficEgressBucket = bucket.egress[i];
    if (row.egress === egress) {
      row.upload += upload;
      row.download += download;
      return;
    }
  }
  bucket.egress.push({ egress: egress, upload: upload, download: download });
}

function ensureBucket(list: TrafficBucket[], start: number): TrafficBucket {
  for (const b of list) {
    if (b.start === start) return b;
  }
  const created: TrafficBucket = { start: start, upload: 0, download: 0, profiles: [], egress: [] };
  list.push(created);
  return created;
}

function flowBytes(v: number | undefined): number {
  return v !== undefined && isBytes(v) ? v : 0;
}

// 原始节点名仅做有界校验；超长或保留前缀不会被截断成另一个节点，而是归为 Unknown 并单独标记。
function boundedObservedEgress(raw: string): string {
  if (raw.length === 0 || raw === TRAFFIC_UNKNOWN_EGRESS || raw.startsWith(LEGACY_EGRESS_PREFIX) ||
    raw.length > TRAFFIC_MAX_EGRESS_NAME_LENGTH) return TRAFFIC_UNKNOWN_EGRESS;
  return raw;
}

// 一致快照：先读取历史闭链终值，再读取同一 Response 中的权威累计总量和活跃连接。
// 活跃连接只采用后读取的 active 值，绝不被早先读取（可能仍更新）的历史值抬高；
// history 只补不在 active 的闭链。新闭链只有起始时间落在本次采样窗口时才可补记终值。
function observeFlows(active: ConnectionInfo[], history: ConnectionInfo[]): Map<string, FlowObserved> {
  const out: Map<string, FlowObserved> = new Map<string, FlowObserved>();
  for (const conn of history) {
    const s: FlowSample = flowSampleFromConnection(conn);
    if (!s.id) continue;
    const up: number = flowBytes(s.upload);
    const down: number = flowBytes(s.download);
    const rawEgress: string = trafficEgressOf(s.chains);
    const rejected: boolean = rawEgress.length > TRAFFIC_MAX_EGRESS_NAME_LENGTH && !rawEgress.startsWith(LEGACY_EGRESS_PREFIX);
    const egress: string = boundedObservedEgress(rawEgress);
    const previous: FlowObserved | undefined = out.get(s.id);
    if (previous === undefined) {
      out.set(s.id, { upload: up, download: down, egress: egress, active: false, startedAt: Date.parse(conn.start), egressRejected: rejected });
    } else {
      previous.upload = Math.max(previous.upload, up);
      previous.download = Math.max(previous.download, down);
      if (previous.egress === TRAFFIC_UNKNOWN_EGRESS && egress !== TRAFFIC_UNKNOWN_EGRESS) previous.egress = egress;
      previous.egressRejected = previous.egressRejected && rejected;
    }
  }
  for (const conn of active) {
    const s: FlowSample = flowSampleFromConnection(conn);
    if (!s.id) continue;
    const up: number = flowBytes(s.upload);
    const down: number = flowBytes(s.download);
    const rawEgress: string = trafficEgressOf(s.chains);
    const rejected: boolean = rawEgress.length > TRAFFIC_MAX_EGRESS_NAME_LENGTH && !rawEgress.startsWith(LEGACY_EGRESS_PREFIX);
    const egress: string = boundedObservedEgress(rawEgress);
    const previous: FlowObserved | undefined = out.get(s.id);
    if (previous === undefined) {
      out.set(s.id, { upload: up, download: down, egress: egress, active: true, startedAt: Date.parse(conn.start), egressRejected: rejected });
    } else if (!previous.active) {
      // 活跃快照权威：若 history 已含该流，完全丢弃历史值，两个方向和出口标签均只用 active 条目。
      previous.upload = up;
      previous.download = down;
      previous.egress = egress;
      previous.egressRejected = rejected;
      previous.active = true;
    } else {
      // 同一活跃快照内若意外重复，只在 active 条目之间取各方向较大值。
      previous.upload = Math.max(previous.upload, up);
      previous.download = Math.max(previous.download, down);
      if (previous.egress === TRAFFIC_UNKNOWN_EGRESS && egress !== TRAFFIC_UNKNOWN_EGRESS) previous.egress = egress;
      previous.egressRejected = previous.egressRejected && rejected;
    }
  }
  return out;
}

// 旧版应用沙箱 JSON 快照：只有通过严格校验才导入数据库，原文件不覆盖。
function parseLegacyDocument(text: string): DesktopTrafficDocument {
  let parsed: DesktopTrafficDocument;
  try { parsed = JSON.parse(text) as DesktopTrafficDocument; }
  catch (e) { throw new Error('TRAFFIC_LEDGER_INVALID_JSON'); }
  return migrateEgressAttribution(parsed);
}

// 用户备份可以是完整导出信封，也可以是旧版原始账本对象；拒绝其它格式。
function parseImportDocument(text: string): DesktopTrafficDocument {
  let parsed: Object;
  try { parsed = JSON.parse(text) as Object; }
  catch (e) { throw new Error('TRAFFIC_IMPORT_INVALID_JSON'); }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) throw new Error('TRAFFIC_IMPORT_INVALID_JSON');
  const envelope: DesktopTrafficExportEnvelope = parsed as DesktopTrafficExportEnvelope;
  if (typeof envelope.format !== 'undefined') {
    // 带 format 的信封必须使用本应用格式；数值等非字符串 format 也是不支持的信封，不回退按旧账本解析。
    if (typeof envelope.format !== 'string' || (envelope.format !== TRAFFIC_EXPORT_FORMAT && envelope.format !== LEGACY_TRAFFIC_FORMAT) || typeof envelope.exportedAt !== 'number' ||
      !Number.isFinite(envelope.exportedAt) || !envelope.ledger) {
      throw new Error('TRAFFIC_IMPORT_UNSUPPORTED_FORMAT');
    }
    if ((envelope.format === LEGACY_TRAFFIC_FORMAT && envelope.ledger.v !== 1) ||
      (envelope.format === TRAFFIC_EXPORT_FORMAT && envelope.ledger.v !== DESKTOP_TRAFFIC_LEDGER_VERSION)) {
      throw new Error('TRAFFIC_IMPORT_UNSUPPORTED_FORMAT');
    }
    return migrateEgressAttribution(envelope.ledger);
  }
  const direct: DesktopTrafficDocument = parsed as DesktopTrafficDocument;
  if (typeof direct.v !== 'number') throw new Error('TRAFFIC_IMPORT_UNSUPPORTED_FORMAT');
  return migrateEgressAttribution(direct);
}

function trafficBucketId(granularity: string, startMs: number): string {
  return (granularity === TRAFFIC_GRANULARITY_HOURLY ? 'hour:' : 'day:') + startMs.toString();
}

function copyStoreSample(row: TrafficStoreSampleRow): TrafficStoreSampleRow {
  return {
    sampleId: row.sampleId, sampledAt: row.sampledAt, bucketId: row.bucketId, episodeKey: row.episodeKey,
    profileId: row.profileId, uploadBytes: row.uploadBytes, downloadBytes: row.downloadBytes,
    egressUploadBytes: row.egressUploadBytes, egressDownloadBytes: row.egressDownloadBytes
  };
}

interface ProfileNodeIdentity { profileId: string; node: string; }

/** 长度前缀确保配置 ID/节点名中含分隔符时不会串账。旧版无关联记录不猜测。 */
export function trafficProfileNodeKey(profileId: string, node: string): string {
  return PROFILE_NODE_PREFIX + profileId.length.toString() + ':' + profileId + node;
}

/** 写入前的统一口径：配置 ID 可作普通记录键；原始出口名与完整组合键同时受上限约束，从不截断改写。 */
export function trafficEgressAttributionAllowed(profileId: string, egress: string): boolean {
  if (!isPlainRecordKey(profileId) || egress.length === 0 || egress.length > TRAFFIC_MAX_EGRESS_NAME_LENGTH ||
    egress === TRAFFIC_UNKNOWN_EGRESS || egress.startsWith(LEGACY_EGRESS_PREFIX)) return false;
  return trafficProfileNodeKey(profileId, egress).length <= TRAFFIC_MAX_EGRESS_KEY_LENGTH;
}

function decodeProfileNodeKey(key: string): ProfileNodeIdentity | undefined {
  if (!key.startsWith(PROFILE_NODE_PREFIX)) return undefined;
  const tail = key.slice(PROFILE_NODE_PREFIX.length);
  const colon = tail.indexOf(':');
  if (colon <= 0 || !/^\d+$/.test(tail.slice(0, colon))) return undefined;
  const length = Number(tail.slice(0, colon));
  const rest = tail.slice(colon + 1);
  if (!Number.isSafeInteger(length) || length < 0 || length >= rest.length) return undefined;
  return { profileId: rest.slice(0, length), node: rest.slice(length) };
}

/** 指定配置下的确认叶子流量。旧数据没有交叉维度，绝不通过总量比例重建。 */
export function trafficNodesForProfile(doc: DesktopTrafficDocument, fromMs: number, toMs: number, profileId: string): TrafficEgressBucket[] {
  const map: Map<string, TrafficEgressBucket> = new Map();
  const add = (bucket: TrafficBucket): void => {
    if (bucket.start < fromMs || bucket.start >= toMs) return;
    for (const e of bucket.egress) {
      const identity = decodeProfileNodeKey(e.egress);
      if (identity === undefined || identity.profileId !== profileId || profileId.length === 0) continue;
      const prior = map.get(identity.node);
      if (prior) { prior.upload = trafficAggregateAdd(prior.upload, e.upload); prior.download = trafficAggregateAdd(prior.download, e.download); }
      else map.set(identity.node, { egress: identity.node, upload: e.upload, download: e.download });
    }
  };
  doc.hourly.forEach(add);
  doc.daily.forEach(add);
  return Array.from(map.values()).sort((a: TrafficEgressBucket, b: TrafficEgressBucket): number =>
    trafficAggregateAdd(b.upload, b.download) - trafficAggregateAdd(a.upload, a.download));
}

export function trafficRangeTotals(doc: DesktopTrafficDocument, fromMs: number, toMs: number): TrafficRangeTotals {
  let upload: number = 0;
  let download: number = 0;
  let profileUpload: number = 0;
  let profileDownload: number = 0;
  let egressUpload: number = 0;
  let egressDownload: number = 0;
  const profiles: Map<string, TrafficProfileBucket> = new Map<string, TrafficProfileBucket>();
  const egress: Map<string, TrafficEgressBucket> = new Map<string, TrafficEgressBucket>();
  const addBucket = (b: TrafficBucket): void => {
    if (b.start < fromMs || b.start >= toMs) return;
    upload = trafficAggregateAdd(upload, b.upload);
    download = trafficAggregateAdd(download, b.download);
    for (const p of b.profiles) {
      profileUpload = trafficAggregateAdd(profileUpload, p.upload);
      profileDownload = trafficAggregateAdd(profileDownload, p.download);
      const prev: TrafficProfileBucket | undefined = profiles.get(p.profileId);
      if (prev) { prev.upload = trafficAggregateAdd(prev.upload, p.upload); prev.download = trafficAggregateAdd(prev.download, p.download); }
      else profiles.set(p.profileId, { profileId: p.profileId, upload: p.upload, download: p.download });
    }
    for (const e of b.egress) {
      if (e.egress.startsWith(LEGACY_EGRESS_PREFIX)) continue;
      egressUpload = trafficAggregateAdd(egressUpload, e.upload);
      egressDownload = trafficAggregateAdd(egressDownload, e.download);
      const identity = decodeProfileNodeKey(e.egress);
      const node = identity ? identity.node : e.egress;
      const prev: TrafficEgressBucket | undefined = egress.get(node);
      if (prev) { prev.upload = trafficAggregateAdd(prev.upload, e.upload); prev.download = trafficAggregateAdd(prev.download, e.download); }
      else egress.set(node, { egress: node, upload: e.upload, download: e.download });
    }
  };
  for (const b of doc.hourly) addBucket(b);
  for (const b of doc.daily) addBucket(b);
  const profileRows: TrafficProfileBucket[] = Array.from(profiles.values());
  profileRows.sort((a: TrafficProfileBucket, b: TrafficProfileBucket): number => trafficAggregateAdd(b.upload, b.download) - trafficAggregateAdd(a.upload, a.download));
  const egressRows: TrafficEgressBucket[] = Array.from(egress.values());
  egressRows.sort((a: TrafficEgressBucket, b: TrafficEgressBucket): number => trafficAggregateAdd(b.upload, b.download) - trafficAggregateAdd(a.upload, a.download));
  return {
    upload: upload, download: download,
    // 只统计可确认明细；钳制保证明细合计永不超过总量。差额由 UI 明确显示为未归因。
    profileUpload: Math.min(profileUpload, upload), profileDownload: Math.min(profileDownload, download),
    egressUpload: Math.min(egressUpload, upload), egressDownload: Math.min(egressDownload, download),
    profiles: profileRows, egress: egressRows
  };
}

function nextDayStart(ms: number): number {
  const d: Date = new Date(ms);
  d.setDate(d.getDate() + 1);
  d.setHours(0, 0, 0, 0);
  return d.getTime();
}

function nextHourStart(ms: number): number {
  return ms + TRAFFIC_HOUR_MS;
}

/** 按日/小时生成有界数量的柱状图分组；旧于小时保留期的数据只在“按日”中可见。 */
export function trafficChartSlots(doc: DesktopTrafficDocument, fromMs: number, toMs: number,
  hourly: boolean, maxBars: number = 36): TrafficChartSlot[] {
  const slots: TrafficChartSlot[] = [];
  if (toMs <= fromMs) return slots;
  const raw: TrafficChartSlot[] = [];
  if (hourly) {
    let cursor: number = trafficHourFloor(fromMs);
    const stepCount: number = Math.max(1, Math.ceil(Math.ceil((toMs - cursor) / TRAFFIC_HOUR_MS) / maxBars));
    while (cursor < toMs && slots.length < maxBars + 1) {
      let end: number = cursor;
      for (let i = 0; i < stepCount; i++) end = nextHourStart(end);
      // 查询区间是右开的 [fromMs,toMs)。压缩步长可能越过末尾，最后一格必须截到查询上界，不能多画未来时间。
      if (end > toMs) end = toMs;
      slots.push({ start: cursor, end: end, upload: 0, download: 0 });
      cursor = end;
    }
    for (const b of doc.hourly) {
      if (b.start < fromMs || b.start >= toMs) continue;
      for (const slot of slots) {
        if (b.start >= slot.start && b.start < slot.end) { slot.upload = trafficAggregateAdd(slot.upload, b.upload); slot.download = trafficAggregateAdd(slot.download, b.download); break; }
      }
    }
    return slots;
  }
  let cursor: number = trafficDayFloor(fromMs);
  const dayStarts: number[] = [];
  while (cursor < toMs) { dayStarts.push(cursor); cursor = nextDayStart(cursor); }
  const stepDays: number = Math.max(1, Math.ceil(dayStarts.length / maxBars));
  for (let i = 0; i < dayStarts.length; i += stepDays) {
    const lastIndex: number = Math.min(dayStarts.length - 1, i + stepDays - 1);
    const end: number = nextDayStart(dayStarts[lastIndex]);
    slots.push({ start: dayStarts[i], end: end, upload: 0, download: 0 });
  }
  for (const slot of slots) { raw.push(slot); }
  const place = (start: number, up: number, down: number): void => {
    if (start < fromMs || start >= toMs) return;
    const day: number = trafficDayFloor(start);
    for (const slot of raw) {
      if (day >= slot.start && day < slot.end) { slot.upload = trafficAggregateAdd(slot.upload, up); slot.download = trafficAggregateAdd(slot.download, down); return; }
    }
  };
  for (const b of doc.hourly) place(b.start, b.upload, b.download);
  for (const b of doc.daily) place(b.start, b.upload, b.download);
  return raw;
}

export function trafficHasRolledDailyInRange(doc: DesktopTrafficDocument, fromMs: number, toMs: number): boolean {
  for (const b of doc.daily) {
    if (b.start >= fromMs && b.start < toMs) return true;
  }
  return false;
}

export class DesktopTrafficLedgerService {
  private static shared: DesktopTrafficLedgerService | null = null;
  private context: common.Context | null = null;
  private store: DesktopTrafficStore | null = null;
  private client: ClashClient = ClashClient.getInstance();
  private listeners: ((state: DesktopTrafficState) => void)[] = [];
  private doc: DesktopTrafficDocument = trafficFreshDocument(Date.now());
  private loaded: boolean = false;
  private loading: boolean = false;
  private sampling: boolean = false;
  private coreKind: string = '';
  private corePhase: string = 'disconnected';
  private coreError: string = '';
  private lastSampleError: string = '';
  private historyError: string = '';
  private storageError: string = '';
  private storageNotice: string = '';
  private revision: number = 0;
  private timer: number = -1;
  private coreListening: boolean = false;
  private sampleBusy: boolean = false;
  private activeSample: Promise<void> | null = null;
  private activeLoad: Promise<void> | null = null;
  private stopTask: Promise<void> | null = null;
  private stopping: boolean = false;
  private writeBusy: boolean = false;
  private activeWrite: Promise<void> | null = null;
  private writeFollowup: boolean = false;
  private maintenance: boolean = false;
  private maintenanceWaiters: (() => void)[] = [];
  private dirty: boolean = false;
  private docRevision: number = 0;
  private lastWriteAt: number = 0;
  private episodeKey: string = '';
  private baselineUp: number = 0;
  private baselineDown: number = 0;
  private flows: Map<string, FlowRecord> = new Map<string, FlowRecord>();
  // 被拒绝方向的累计需求不丢弃：记录已确认但暂未分配的桶容量，追平后仅归因不超过已确认容量的字节。
  private heldUp: boolean = false;
  private heldDown: boolean = false;
  private carryUp: number = 0;
  private carryDown: number = 0;
  private carryBucketStart: number = 0;
  // 增量落盘的待写集合；performFlush 同步取走，失败时并回，成功只清除本次捕获的行。
  private dirtyBuckets: Map<string, TrafficBucket> = new Map<string, TrafficBucket>();
  private dirtyNames: Set<string> = new Set<string>();
  private removedBucketIds: Set<string> = new Set<string>();
  private quotaExhausted: boolean = false;
  // 以源桶对象为键缓存只读副本；桶被改动时删除对应项，整本替换时旧键自然失配并在下次快照清除。
  private bucketCopies: Map<TrafficBucket, TrafficBucket> = new Map<TrafficBucket, TrafficBucket>();
  private pendingSamples: TrafficStoreSampleRow[] = [];
  private coreListener: (snap: DesktopCoreSnapshot) => void = (snap: DesktopCoreSnapshot): void => { this.onCore(snap); };

  static getInstance(): DesktopTrafficLedgerService {
    if (DesktopTrafficLedgerService.shared === null) DesktopTrafficLedgerService.shared = new DesktopTrafficLedgerService();
    return DesktopTrafficLedgerService.shared;
  }

  /** 供界面读取的快照：历史桶极少变化，只复制改动过的桶。返回值为只读，不得修改。 */
  private snapshotDocument(): DesktopTrafficDocument {
    const copies: Map<TrafficBucket, TrafficBucket> = new Map<TrafficBucket, TrafficBucket>();
    const reuse = (source: TrafficBucket): TrafficBucket => {
      const copy: TrafficBucket = this.bucketCopies.get(source) ?? copyBucket(source);
      copies.set(source, copy);
      return copy;
    };
    const names: Record<string, string> = {};
    for (const k of Object.keys(this.doc.profileNames)) names[k] = this.doc.profileNames[k];
    const snapshot: DesktopTrafficDocument = {
      v: this.doc.v, anchorAt: this.doc.anchorAt, lastSyncAt: this.doc.lastSyncAt,
      hourly: this.doc.hourly.map(reuse), daily: this.doc.daily.map(reuse), profileNames: names
    };
    this.bucketCopies = copies;
    return snapshot;
  }

  state(): DesktopTrafficState {
    return {
      loaded: this.loaded, loading: this.loading, sampling: this.sampling,
      coreKind: this.coreKind, corePhase: this.corePhase, coreError: this.coreError,
      lastSampleError: this.lastSampleError, historyError: this.historyError, storageError: this.storageError,
      storageNotice: this.storageNotice, doc: this.snapshotDocument(), revision: this.revision
    };
  }

  subscribe(listener: (state: DesktopTrafficState) => void): void {
    const exists: boolean = this.listeners.includes(listener);
    if (!exists) this.listeners.push(listener);
    listener(this.state());
  }

  unsubscribe(listener: (state: DesktopTrafficState) => void): void {
    this.listeners = this.listeners.filter((fn: (state: DesktopTrafficState) => void): boolean => fn !== listener);
  }

  private publish(): void {
    this.revision += 1;
    if (this.listeners.length === 0) return;
    const state: DesktopTrafficState = this.state();
    for (const fn of this.listeners) fn(state);
  }

  private ledgerPath(): string {
    return (this.context as common.Context).filesDir + '/' + LEDGER_FILE_NAME;
  }

  /** 由电脑端 Ability 在隐私同意后启动；与流量页面可见性无关。 */
  async start(context: common.UIAbilityContext): Promise<void> {
    if (this.stopTask !== null) await this.stopTask;
    this.context = context;
    if (!this.coreListening) {
      this.coreListening = true;
      desktopCore.subscribe(this.coreListener);
    }
    if (this.timer === -1) {
      this.timer = setInterval((): void => { void this.tick(); }, 1000);
    }
    if (!this.loaded && this.activeLoad === null) this.beginLoad();
    const load = this.activeLoad;
    if (load !== null) await load;
  }

  private beginLoad(): void {
    this.loading = true;
    this.storageError = '';
    this.publish();
    const task = this.loadLedger();
    this.activeLoad = task;
    void task.then((): void => { if (this.activeLoad === task) this.activeLoad = null; });
  }

  retryLoad(): void {
    if (this.loading || this.loaded || this.context === null || this.stopping) return;
    this.beginLoad();
  }

  /** Core 正式断开前调用（仍为 connected）。先等待在途采样，再读取最后一次真实累计值并落盘。 */
  async finalSampleBeforeDisconnect(): Promise<void> {
    if (this.stopping) return;
    const load = this.activeLoad;
    if (load !== null) await load;
    const sample = this.activeSample;
    if (sample !== null) await sample;
    if (!this.stopping && this.isCoreSampling(desktopCore.state())) await this.sampleNow();
    await this.flush(true);
  }

  /** Ability 销毁时停止定时器和订阅。等待在途工作；失败保留内存脏数据供下次启动重试。 */
  stop(): Promise<void> {
    if (this.stopTask !== null) return this.stopTask;
    this.stopping = true;
    if (this.timer !== -1) { clearInterval(this.timer); this.timer = -1; }
    if (this.coreListening) { desktopCore.unsubscribe(this.coreListener); this.coreListening = false; }
    const task = this.performStop();
    this.stopTask = task;
    void task.then((): void => { if (this.stopTask === task) this.stopTask = null; this.stopping = false; });
    return task;
  }

  private async performStop(): Promise<void> {
    const load = this.activeLoad;
    if (load !== null) await load;
    const sample = this.activeSample;
    if (sample !== null) await sample;
    // 等待已取得写权限的维护事务结束，再采样/关闭数据库。
    if (this.maintenance) await new Promise<void>((resolve): void => { this.maintenanceWaiters.push(resolve); });
    if (this.isCoreSampling(desktopCore.state())) await this.performSample();
    if (!this.maintenance) {
      await this.flush(true);
      if (!this.dirty && this.store !== null) {
        const store = this.store;
        try {
          await store.close();
          this.store = null;
          this.loaded = false;
        } catch (e) {
          this.storageError = errorText(e);
          this.store = null;
          this.loaded = false;
        }
      }
    }
    this.context = null;
    this.sampling = false;
    this.resetFlowTracking();
    this.publish();
  }

  /** 首次启动：新建 RDB 初始锚点；旧 JSON 仅成功提交到 RDB 后才成为备份，失败时两处原数据均不覆盖。 */
  private async loadLedger(): Promise<void> {
    let candidate: DesktopTrafficStore | null = null;
    try {
      const ctx: common.Context = this.context as common.Context;
      candidate = new DesktopTrafficStore();
      await candidate.open(ctx);
      const stored: TrafficStoreSnapshot | null = await candidate.readSnapshot();
      let doc: DesktopTrafficDocument;
      let removeLegacyCopy: boolean = false;
      if (stored !== null) {
        doc = this.documentFromStore(stored);
        if (stored.state.ledgerVersion === 1) {
          doc = migrateEgressAttribution(doc);
          // 原始 v1 标签及字节仍保留在数据库，节点排行不再将它们冒充确认的节点。
          await candidate.replaceSnapshot(this.toStoreCommit(doc, []), false);
        }
        removeLegacyCopy = true;
      } else {
        const path: string = this.ledgerPath();
        if (await fileIo.access(path)) {
          doc = parseLegacyDocument(await fileIo.readText(path));
          removeLegacyCopy = true;
        } else {
          doc = trafficFreshDocument(Date.now());
        }
        // 导入事务同时写初始锚点和全部聚合行；样本为空，替换语义避免残留任何旧行。
        await candidate.replaceSnapshot(this.toStoreCommit(doc, []), true);
      }
      this.store = candidate;
      this.doc = doc;
      this.pendingSamples = [];
      this.clearIncrementalTracking();
      this.quotaExhausted = this.hasSaturatedBucket();
      this.dirty = false;
      this.docRevision += 1;
      this.loaded = true;
      this.storageError = '';
      this.storageNotice = '';
      const core: DesktopCoreSnapshot = desktopCore.state();
      this.applyCoreState(core, false);
      this.publish();
      if (removeLegacyCopy) await this.cleanupLegacy();
      if (!this.stopping && this.isCoreSampling(core)) void this.sampleNow();
    } catch (e) {
      if (candidate !== null && candidate !== this.store) {
        try { await candidate.close(); } catch (closeError) {
          console.warn('[DesktopTrafficLedger] close after load failure: ' + errorText(closeError));
        }
      }
      this.store = null;
      this.loaded = false;
      this.storageError = errorText(e);
      console.warn('[DesktopTrafficLedger] load failed: ' + this.storageError);
      this.publish();
    } finally {
      this.loading = false;
      this.publish();
    }
  }

  /** 把同一读事务取得的行恢复为既有文档模型；引用缺失、代号不一致、越界整数均报错而非空账本。 */
  private documentFromStore(snapshot: TrafficStoreSnapshot): DesktopTrafficDocument {
    const state: TrafficStoreStateRow = snapshot.state;
    if (state.schemaVersion !== DESKTOP_TRAFFIC_DB_SCHEMA_VERSION) throw new Error('TRAFFIC_DB_SCHEMA_UNSUPPORTED');
    if (state.ledgerVersion !== 1 && state.ledgerVersion !== DESKTOP_TRAFFIC_LEDGER_VERSION) throw new Error('TRAFFIC_DB_LEDGER_VERSION_UNSUPPORTED');
    if (!Number.isSafeInteger(state.generation) || state.generation < 1) throw new Error('TRAFFIC_DB_GENERATION_INVALID');
    const byId: Map<string, TrafficBucket> = new Map<string, TrafficBucket>();
    const hourly: TrafficBucket[] = [];
    const daily: TrafficBucket[] = [];
    for (const row of snapshot.buckets) {
      if (row.generation !== state.generation) throw new Error('TRAFFIC_DB_GENERATION_MISMATCH');
      if (!isTimestamp(row.startMs) || !isBytes(row.uploadBytes) || !isBytes(row.downloadBytes)) {
        throw new Error('TRAFFIC_LEDGER_INVALID_BUCKET');
      }
      if (row.granularity !== TRAFFIC_GRANULARITY_HOURLY && row.granularity !== TRAFFIC_GRANULARITY_DAILY) {
        throw new Error('TRAFFIC_LEDGER_INVALID_BUCKET');
      }
      if (row.bucketId !== trafficBucketId(row.granularity, row.startMs)) throw new Error('TRAFFIC_DB_BUCKET_ID_INVALID');
      if (byId.has(row.bucketId)) throw new Error('TRAFFIC_LEDGER_INVALID_BUCKET');
      const bucket: TrafficBucket = {
        start: row.startMs, upload: row.uploadBytes, download: row.downloadBytes, profiles: [], egress: []
      };
      byId.set(row.bucketId, bucket);
      if (row.granularity === TRAFFIC_GRANULARITY_HOURLY) hourly.push(bucket); else daily.push(bucket);
    }
    for (const row of snapshot.profileBytes) {
      if (row.generation !== state.generation) throw new Error('TRAFFIC_DB_GENERATION_MISMATCH');
      const bucket: TrafficBucket | undefined = byId.get(row.bucketId);
      if (bucket === undefined) throw new Error('TRAFFIC_DB_ORPHAN_PROFILE');
      if (!isBytes(row.uploadBytes) || !isBytes(row.downloadBytes)) throw new Error('TRAFFIC_LEDGER_INVALID_PROFILE');
      bucket.profiles.push({ profileId: row.profileId, upload: row.uploadBytes, download: row.downloadBytes });
    }
    for (const row of snapshot.egressBytes) {
      if (row.generation !== state.generation) throw new Error('TRAFFIC_DB_GENERATION_MISMATCH');
      const bucket: TrafficBucket | undefined = byId.get(row.bucketId);
      if (bucket === undefined) throw new Error('TRAFFIC_DB_ORPHAN_EGRESS');
      if (!isBytes(row.uploadBytes) || !isBytes(row.downloadBytes)) throw new Error('TRAFFIC_LEDGER_INVALID_EGRESS');
      bucket.egress.push({ egress: row.egressLabel, upload: row.uploadBytes, download: row.downloadBytes });
    }
    const names: Record<string, string> = {};
    for (const row of snapshot.names) {
      if (row.generation !== state.generation) throw new Error('TRAFFIC_DB_GENERATION_MISMATCH');
      names[row.profileId] = row.displayName;
    }
    const doc: DesktopTrafficDocument = {
      v: state.ledgerVersion, anchorAt: state.anchorAt, lastSyncAt: state.lastSyncAt,
      hourly: hourly, daily: daily, profileNames: names
    };
    validateDocument(doc);
    doc.hourly.sort((a: TrafficBucket, b: TrafficBucket): number => a.start - b.start);
    doc.daily.sort((a: TrafficBucket, b: TrafficBucket): number => a.start - b.start);
    return doc;
  }

  /** 把严格校验后的文档映射成稳定主键行；generation 由事务分配，此处的 0 不写入数据库。 */
  private toStoreCommit(doc: DesktopTrafficDocument, samples: TrafficStoreSampleRow[]): TrafficStoreCommit {
    const valid: DesktopTrafficDocument = validateDocument(doc);
    const buckets: TrafficStoreBucketRow[] = [];
    const profiles: TrafficStoreProfileRow[] = [];
    const egress: TrafficStoreEgressRow[] = [];
    const addBucket = (granularity: string, source: TrafficBucket): void => {
      const bucketId: string = trafficBucketId(granularity, source.start);
      buckets.push({
        bucketId: bucketId, granularity: granularity, startMs: source.start,
        uploadBytes: source.upload, downloadBytes: source.download, generation: 0
      });
      for (const p of source.profiles) {
        profiles.push({
          bucketId: bucketId, profileId: p.profileId, uploadBytes: p.upload, downloadBytes: p.download, generation: 0
        });
      }
      for (const e of source.egress) {
        egress.push({
          bucketId: bucketId, egressLabel: e.egress, uploadBytes: e.upload, downloadBytes: e.download, generation: 0
        });
      }
    };
    for (const bucket of valid.hourly) addBucket(TRAFFIC_GRANULARITY_HOURLY, bucket);
    for (const bucket of valid.daily) addBucket(TRAFFIC_GRANULARITY_DAILY, bucket);
    const names: TrafficStoreNameRow[] = [];
    for (const key of Object.keys(valid.profileNames)) {
      names.push({ profileId: key, displayName: valid.profileNames[key], generation: 0 });
    }
    const sampleCopies: TrafficStoreSampleRow[] = samples.map((row: TrafficStoreSampleRow): TrafficStoreSampleRow => copyStoreSample(row));
    return {
      ledgerVersion: valid.v, anchorAt: valid.anchorAt, lastSyncAt: valid.lastSyncAt,
      buckets: buckets, profileBytes: profiles, egressBytes: egress, names: names, samples: sampleCopies
    };
  }

  /** 账本额度耗尽或触及 2^52 上限时保持告警，直到清理后重新评估；不因一次成功落盘而伪装已恢复。 */
  private hasSaturatedBucket(): boolean {
    for (const b of this.doc.hourly) {
      if (b.upload === TRAFFIC_BYTE_LIMIT || b.download === TRAFFIC_BYTE_LIMIT) return true;
    }
    for (const b of this.doc.daily) {
      if (b.upload === TRAFFIC_BYTE_LIMIT || b.download === TRAFFIC_BYTE_LIMIT) return true;
    }
    return false;
  }

  /** 只序列化本次脏桶、脏名称、墓碑与样本；不扫描或复制历史桶，落盘成本随变更量而非账本总长度增长。 */
  private toStoreIncremental(bucketSource: Map<string, TrafficBucket>, nameSource: Set<string>,
    removedSource: Set<string>, samples: TrafficStoreSampleRow[]): TrafficStoreIncremental {
    const buckets: TrafficStoreBucketRow[] = [];
    const profiles: TrafficStoreProfileRow[] = [];
    const egress: TrafficStoreEgressRow[] = [];
    bucketSource.forEach((source: TrafficBucket, dirtyId: string): void => {
      // 同时被滚桶移除的旧小时行由墓碑删除，不能再以绝对行写回复活。
      if (removedSource.has(dirtyId)) return;
      validateBucket(source, TRAFFIC_MAX_EGRESS_KEY_LENGTH);
      const hourId: string = trafficBucketId(TRAFFIC_GRANULARITY_HOURLY, source.start);
      const dayId: string = trafficBucketId(TRAFFIC_GRANULARITY_DAILY, source.start);
      let granularity: string = '';
      if (dirtyId === hourId) granularity = TRAFFIC_GRANULARITY_HOURLY;
      else if (dirtyId === dayId) granularity = TRAFFIC_GRANULARITY_DAILY;
      if (granularity.length === 0) throw new Error('TRAFFIC_INCREMENTAL_BUCKET_INVALID');
      buckets.push({
        bucketId: dirtyId, granularity: granularity, startMs: source.start,
        uploadBytes: source.upload, downloadBytes: source.download, generation: 0
      });
      for (const p of source.profiles) {
        profiles.push({
          bucketId: dirtyId, profileId: p.profileId, uploadBytes: p.upload, downloadBytes: p.download, generation: 0
        });
      }
      for (const e of source.egress) {
        egress.push({
          bucketId: dirtyId, egressLabel: e.egress, uploadBytes: e.upload, downloadBytes: e.download, generation: 0
        });
      }
    });
    const names: TrafficStoreNameRow[] = [];
    nameSource.forEach((profileId: string): void => {
      const displayName: string = this.doc.profileNames[profileId];
      if (!isPlainRecordKey(profileId) || typeof displayName !== 'string' || displayName.length > TRAFFIC_MAX_PROFILE_NAME_LENGTH) {
        throw new Error('TRAFFIC_LEDGER_INVALID_NAMES');
      }
      names.push({ profileId: profileId, displayName: displayName, generation: 0 });
    });
    const removed: string[] = [];
    removedSource.forEach((id: string): void => { removed.push(id); });
    const sampleCopies: TrafficStoreSampleRow[] = samples.map((row: TrafficStoreSampleRow): TrafficStoreSampleRow => copyStoreSample(row));
    return {
      ledgerVersion: this.doc.v, anchorAt: this.doc.anchorAt, lastSyncAt: this.doc.lastSyncAt,
      buckets: buckets, profileBytes: profiles, egressBytes: egress, names: names,
      removedBucketIds: removed, samples: sampleCopies
    };
  }

  private isCoreSampling(core: DesktopCoreSnapshot): boolean {
    return core.phase === 'connected' && (core.kind === 'local' || core.kind === 'tun');
  }

  /** 新会话或计数复位后，跨采样暂存的归因容量不再有效，必须一并清零。 */
  private resetAttributionHold(): void {
    this.heldUp = false;
    this.heldDown = false;
    this.carryUp = 0;
    this.carryDown = 0;
    this.carryBucketStart = 0;
  }

  private resetFlowTracking(): void {
    this.episodeKey = '';
    this.baselineUp = 0;
    this.baselineDown = 0;
    this.flows.clear();
    this.resetAttributionHold();
  }

  private applyCoreState(core: DesktopCoreSnapshot, emit: boolean): boolean {
    const active: boolean = this.isCoreSampling(core);
    const changed: boolean = this.sampling !== active || this.corePhase !== core.phase || this.coreKind !== core.kind || this.coreError !== core.error;
    const wasSampling: boolean = this.sampling;
    this.sampling = active;
    this.corePhase = core.phase;
    this.coreKind = core.kind;
    this.coreError = core.error;
    if (!active) {
      // 同一已确认 TUN 会话正在应用参数时 Core 临时标为 connecting，仍保留原 episode。
      // 新连接的 startedAt=0，不同配置/接入方式、明确断开或错误均重设，绝不跨会话归因。
      const episode = core.kind + '|' + core.profileId + '|' + core.startedAt.toString();
      const sameReload = core.phase === 'connecting' && core.kind === 'tun' && core.startedAt > 0 &&
        episode === this.episodeKey;
      if (!sameReload) {
        this.resetFlowTracking();
        this.historyError = '';
        this.lastSampleError = '';
      }
    }
    if (emit && changed) this.publish();
    return !wasSampling && active;
  }

  private onCore(core: DesktopCoreSnapshot): void {
    const became: boolean = this.applyCoreState(core, true);
    if (became && this.loaded && !this.sampleBusy && !this.maintenance) void this.sampleNow();
  }

  private async tick(): Promise<void> {
    if (!this.loaded || this.maintenance || this.stopping) return;
    const core: DesktopCoreSnapshot = desktopCore.state();
    if (this.isCoreSampling(core)) {
      await this.sampleNow();
    }
    if (!this.maintenance && this.dirty && this.activeWrite === null && Date.now() - this.lastWriteAt >= PERSIST_INTERVAL_MS) {
      await this.flush(false);
    }
  }

  private failSample(message: string): void {
    this.lastSampleError = message;
    this.publish();
  }

  sampleNow(): Promise<void> {
    if (this.activeSample !== null) return this.activeSample;
    if (this.stopping || !this.loaded || this.context === null || this.maintenance) return Promise.resolve();
    const task = this.performSample();
    this.activeSample = task;
    void task.then((): void => { if (this.activeSample === task) this.activeSample = null; });
    return task;
  }

  private async performSample(): Promise<void> {
    if (this.sampleBusy || !this.loaded || this.context === null || this.maintenance) return;
    const core: DesktopCoreSnapshot = desktopCore.state();
    if (!this.isCoreSampling(core)) return;
    this.sampleBusy = true;
    try {
      if (this.client.getState() !== ClashClientState.Connected) {
        this.failSample('TRAFFIC_CHANNEL_UNAVAILABLE');
        return;
      }
      // 先读取可能滞后的历史闭链，再读取同一响应内原子取得的权威累计总量与活跃快照。
      // 这样仅用早先历史终值补不在 active 的闭链，其累计值不会领先于随后读到的总量；活跃流永不采用历史值。
      let history: ConnectionInfo[] = [];
      let historyError: string = '';
      // 采样窗口下界取快照读取时刻：读取之后、本次 apply 之前建立并关闭的短连接，
      // 会在下一次采样以历史终值出现，必须仍被判定为「上次成功采样后建立」才能归因。
      const readAt: number = Date.now();
      try {
        const histRaw: string = await this.client.request(RpcMethod.GetRequestList, [], RPC_TIMEOUT_MS);
        const histParsed: ConnectionInfo[] | null = JSON.parse(histRaw) as ConnectionInfo[] | null;
        if (Array.isArray(histParsed)) history = histParsed;
        else if (histParsed !== null) historyError = 'TRAFFIC_HISTORY_INVALID';
      } catch (e) { historyError = errorText(e); }
      let rawText: string = '';
      try {
        rawText = await this.client.request(RpcMethod.QueryConnections, [], RPC_TIMEOUT_MS);
      } catch (e) { this.failSample(errorText(e)); return; }
      let payload: ConnectionsPayload;
      try { payload = JSON.parse(rawText) as ConnectionsPayload; }
      catch (e) { this.failSample('TRAFFIC_INVALID_RESPONSE'); return; }
      if (!payload || payload.uploadTotal === undefined || payload.downloadTotal === undefined ||
        !isBytes(payload.uploadTotal) || !isBytes(payload.downloadTotal)) {
        this.failSample('TRAFFIC_INVALID_COUNTERS');
        return;
      }
      const rawUp: number = payload.uploadTotal;
      const rawDown: number = payload.downloadTotal;
      // Go 的 nil slice 编码为 null，是合法空集合；其它非数组结构仍作为协议错误。
      if (payload.connections !== null && !Array.isArray(payload.connections)) {
        this.failSample('TRAFFIC_INVALID_CONNECTIONS');
        return;
      }
      const active: ConnectionInfo[] = Array.isArray(payload.connections) ? payload.connections : [];
      const after: DesktopCoreSnapshot = desktopCore.state();
      if (this.client.getState() !== ClashClientState.Connected || after.phase !== 'connected' || after.kind !== core.kind ||
        after.startedAt !== core.startedAt || after.profileId !== core.profileId) {
        return;
      }
      // 清理/导入期间在途的采样不进入新账本；维护结束后会以当时内核累计值重建基线。
      if (this.maintenance) return;
      this.applySample(core, rawUp, rawDown, active, history, historyError, readAt);
    } catch (e) {
      // 例如内核返回结构异常的连接记录。保留上次成功账本，不把异常样本计入，也不让定时器产生未处理拒绝。
      this.failSample(errorText(e));
    } finally {
      this.sampleBusy = false;
    }
  }

  private seedFlows(observed: Map<string, FlowObserved>): void {
    this.flows.clear();
    observed.forEach((obs: FlowObserved, id: string): void => {
      this.flows.set(id, { upload: obs.upload, download: obs.download, egress: obs.egress });
    });
  }

  private beginEpisode(core: DesktopCoreSnapshot, rawUp: number, rawDown: number, observed: Map<string, FlowObserved>, now: number): void {
    this.episodeKey = core.kind + '|' + core.profileId + '|' + core.startedAt.toString();
    this.baselineUp = rawUp;
    this.baselineDown = rawDown;
    this.seedFlows(observed);
    this.resetAttributionHold();
    this.doc.lastSyncAt = now;
    if (isPlainRecordKey(core.profileId) && core.profileName.length > 0 && core.profileName.length <= TRAFFIC_MAX_PROFILE_NAME_LENGTH &&
      this.doc.profileNames[core.profileId] !== core.profileName) {
      this.doc.profileNames[core.profileId] = core.profileName;
      this.dirtyNames.add(core.profileId);
    }
    this.docRevision += 1;
    this.dirty = true;
  }

  private rollOldBuckets(now: number): void {
    // 包含今天在内保留最近 TRAFFIC_HOUR_RETENTION_DAYS 个本地自然日的小时明细。
    const cutoffDay: number = trafficDayFloor(now - (TRAFFIC_HOUR_RETENTION_DAYS - 1) * TRAFFIC_DAY_MS);
    const remain: TrafficBucket[] = [];
    let changed: boolean = false;
    for (const b of this.doc.hourly) {
      const day: number = trafficDayFloor(b.start);
      if (day < cutoffDay) {
        const target: TrafficBucket = ensureBucket(this.doc.daily, day);
        if (mergeRolledBucket(target, b)) this.quotaExhausted = true;
        const hourId: string = trafficBucketId(TRAFFIC_GRANULARITY_HOURLY, b.start);
        this.dirtyBuckets.delete(hourId);
        this.removedBucketIds.add(hourId);
        this.dirtyBuckets.set(trafficBucketId(TRAFFIC_GRANULARITY_DAILY, day), target);
        this.bucketCopies.delete(target);
        changed = true;
      } else {
        remain.push(b);
      }
    }
    if (changed) {
      this.doc.hourly = remain;
      this.doc.daily.sort((a: TrafficBucket, b: TrafficBucket): number => a.start - b.start);
    }
  }

  private makeSampleRow(core: DesktopCoreSnapshot, rawUp: number, rawDown: number, deltaUp: number, deltaDown: number,
    creditedUp: number, creditedDown: number, bucketId: string, now: number): TrafficStoreSampleRow {
    const episode: string = core.kind + '|' + core.profileId + '|' + core.startedAt.toString();
    // 长度前缀隔离 profileId 内的分隔符；权威累计值决定一次增量观测的稳定身份。
    const sampleId: string = 'v1|' + core.kind + '|' + core.profileId.length.toString() + '|' + core.profileId + '|' +
      core.startedAt.toString() + '|' + rawUp.toString() + '|' + rawDown.toString();
    return {
      sampleId: sampleId, sampledAt: now, bucketId: bucketId, episodeKey: episode, profileId: core.profileId,
      uploadBytes: deltaUp, downloadBytes: deltaDown, egressUploadBytes: creditedUp, egressDownloadBytes: creditedDown
    };
  }

  private applySample(core: DesktopCoreSnapshot, rawUp: number, rawDown: number, active: ConnectionInfo[],
    history: ConnectionInfo[], historyError: string, readAt: number = -1): void {
    if (this.maintenance) return;
    const now: number = Date.now();
    // 窗口下界用快照读取时刻而非 apply 时刻，避免两次读取之间建立并关闭的短连接被永久漏记。
    const windowStart: number = readAt >= 0 ? readAt : now;
    const hourStart: number = trafficHourFloor(now);
    const observed: Map<string, FlowObserved> = observeFlows(active, history);
    const historyOk: boolean = historyError.length === 0;
    const episode: string = core.kind + '|' + core.profileId + '|' + core.startedAt.toString();
    if (episode !== this.episodeKey) {
      this.beginEpisode(core, rawUp, rawDown, observed, windowStart);
      const nameRejected: boolean = core.profileId.length > 0 && core.profileName.length > TRAFFIC_MAX_PROFILE_NAME_LENGTH;
      this.lastSampleError = this.quotaExhausted ? TRAFFIC_ERROR_BYTE_QUOTA : (nameRejected ? TRAFFIC_ERROR_NODE_KEY_REJECTED : '');
      this.historyError = historyError;
      this.publish();
      return;
    }
    if (rawUp < this.baselineUp || rawDown < this.baselineDown) {
      // 外部分组/计数复位：不制造负用量，也不把复位前的连接累计归到新锚点。
      this.baselineUp = rawUp;
      this.baselineDown = rawDown;
      this.seedFlows(observed);
      this.resetAttributionHold();
      this.doc.lastSyncAt = windowStart;
      this.lastSampleError = this.quotaExhausted ? TRAFFIC_ERROR_BYTE_QUOTA : 'TRAFFIC_COUNTERS_REBASED';
      this.historyError = historyError;
      this.docRevision += 1;
      this.dirty = true;
      this.publish();
      return;
    }
    const deltaUp: number = rawUp - this.baselineUp;
    const deltaDown: number = rawDown - this.baselineDown;
    // 暂缓只跨同一自然小时：确认容量在整点失效时释放旧需求而不把它挪到下一小时，防止时间归因错位。
    if (this.heldUp && this.carryBucketStart !== hourStart) { this.heldUp = false; this.carryUp = 0; }
    if (this.heldDown && this.carryBucketStart !== hourStart) { this.heldDown = false; this.carryDown = 0; }
    const wasHeldUp: boolean = this.heldUp;
    const wasHeldDown: boolean = this.heldDown;
    const profileKeyOk: boolean = isPlainRecordKey(core.profileId);
    const namedUp: Map<string, number> = new Map<string, number>();
    const namedDown: Map<string, number> = new Map<string, number>();
    let knownUp: number = 0;
    let knownDown: number = 0;
    let keyRejected: boolean = false;
    observed.forEach((obs: FlowObserved, id: string): void => {
      let rec: FlowRecord | undefined = this.flows.get(id);
      let du: number = 0;
      let dd: number = 0;
      if (rec === undefined) {
        // 新流先以零作为归属基线；只有被确认的方向才在下方推进，拒绝时保留完整待确认需求。
        rec = { upload: 0, download: 0, egress: obs.egress };
        this.flows.set(id, rec);
        // 关闭事件缓冲能补齐两个活跃采样之间结束的短连接。只有明确在上次成功采样后
        // 建立的连接才计完整终值，避免启动、清理或重连时把旧历史重新计入当前小时。
        if (obs.active || (Number.isFinite(obs.startedAt) && obs.startedAt >= this.doc.lastSyncAt && obs.startedAt <= now)) {
          du = obs.upload; dd = obs.download;
        }
      } else {
        if (obs.upload > rec.upload) { du = obs.upload - rec.upload; }
        if (obs.download > rec.download) { dd = obs.download - rec.download; }
        if (obs.egressRejected) rec.egress = TRAFFIC_UNKNOWN_EGRESS;
        else if (rec.egress === TRAFFIC_UNKNOWN_EGRESS && obs.egress !== TRAFFIC_UNKNOWN_EGRESS) rec.egress = obs.egress;
      }
      if (du > 0 || dd > 0) {
        if (obs.egressRejected) {
          keyRejected = true;
        } else if (rec.egress.length > 0 && rec.egress !== TRAFFIC_UNKNOWN_EGRESS) {
          if (trafficEgressAttributionAllowed(core.profileId, rec.egress)) {
            if (du > 0) {
              knownUp = trafficAggregateAdd(knownUp, du);
              namedUp.set(rec.egress, trafficAggregateAdd(namedUp.get(rec.egress) ?? 0, du));
            }
            if (dd > 0) {
              knownDown = trafficAggregateAdd(knownDown, dd);
              namedDown.set(rec.egress, trafficAggregateAdd(namedDown.get(rec.egress) ?? 0, dd));
            }
          } else {
            keyRejected = true;
          }
        }
      }
    });
    // 每方向独立闸门：需求不超过本次权威增量（或此前暂存的已确认容量）才分配；拒绝则不推进此方向 rec。
    const gateUp: TrafficAttributionGate = trafficAttributionGate(knownUp, deltaUp, wasHeldUp, this.carryUp);
    const gateDown: TrafficAttributionGate = trafficAttributionGate(knownDown, deltaDown, wasHeldDown, this.carryDown);
    const acceptUp: boolean = gateUp.accepted;
    const acceptDown: boolean = gateDown.accepted;
    this.heldUp = gateUp.held;
    this.heldDown = gateDown.held;
    this.carryUp = gateUp.carry;
    this.carryDown = gateDown.carry;
    if (this.heldUp || this.heldDown) {
      if (this.carryBucketStart !== hourStart) this.carryBucketStart = hourStart;
    } else {
      this.carryBucketStart = 0;
    }
    let creditedNamedUp: number = 0;
    let creditedNamedDown: number = 0;
    if (deltaUp > 0 || deltaDown > 0) {
      const bucket: TrafficBucket = ensureBucket(this.doc.hourly, hourStart);
      const oldUp: number = bucket.upload;
      const oldDown: number = bucket.download;
      if (deltaUp > 0) {
        if (oldUp > TRAFFIC_BYTE_LIMIT - deltaUp) this.quotaExhausted = true;
        bucket.upload = Math.min(TRAFFIC_BYTE_LIMIT, oldUp + deltaUp);
      }
      if (deltaDown > 0) {
        if (oldDown > TRAFFIC_BYTE_LIMIT - deltaDown) this.quotaExhausted = true;
        bucket.download = Math.min(TRAFFIC_BYTE_LIMIT, oldDown + deltaDown);
      }
      if (bucket.upload === TRAFFIC_BYTE_LIMIT || bucket.download === TRAFFIC_BYTE_LIMIT) this.quotaExhausted = true;
      // 分项只能使用实际保留在桶内的字节，配额已截掉的尾部绝不再出现在配置或节点分项中。
      const retainedUp: number = bucket.upload - oldUp;
      const retainedDown: number = bucket.download - oldDown;
      if (profileKeyOk) addProfileBytes(bucket, core.profileId, retainedUp, retainedDown);
      if (acceptUp && namedUp.size > 0) {
        let egressUsed: number = 0;
        for (const row of bucket.egress) egressUsed += row.upload;
        let room: number = bucket.upload - egressUsed;
        namedUp.forEach((bytes: number, egress: string): void => {
          const credit: number = Math.min(bytes, Math.max(0, room));
          if (credit < bytes) this.quotaExhausted = true;
          if (credit > 0 && trafficEgressAttributionAllowed(core.profileId, egress)) {
            addEgressBytes(bucket, trafficProfileNodeKey(core.profileId, egress), credit, 0);
            creditedNamedUp = trafficAggregateAdd(creditedNamedUp, credit);
            room -= credit;
          }
        });
      }
      if (acceptDown && namedDown.size > 0) {
        let egressUsed: number = 0;
        for (const row of bucket.egress) egressUsed += row.download;
        let room: number = bucket.download - egressUsed;
        namedDown.forEach((bytes: number, egress: string): void => {
          const credit: number = Math.min(bytes, Math.max(0, room));
          if (credit < bytes) this.quotaExhausted = true;
          if (credit > 0 && trafficEgressAttributionAllowed(core.profileId, egress)) {
            addEgressBytes(bucket, trafficProfileNodeKey(core.profileId, egress), 0, credit);
            creditedNamedDown = trafficAggregateAdd(creditedNamedDown, credit);
            room -= credit;
          }
        });
      }
      this.doc.hourly.sort((a: TrafficBucket, b: TrafficBucket): number => a.start - b.start);
      this.rollOldBuckets(now);
      this.dirtyBuckets.set(trafficBucketId(TRAFFIC_GRANULARITY_HOURLY, hourStart), bucket);
      this.bucketCopies.delete(bucket);
      this.pendingSamples.push(this.makeSampleRow(core, rawUp, rawDown, deltaUp, deltaDown,
        creditedNamedUp, creditedNamedDown, trafficBucketId(TRAFFIC_GRANULARITY_HOURLY, hourStart), now));
    }
    // 仅接受方向推进 rec；拒绝方向保留原基线，后续样本才能补记而非永久丢失。
    observed.forEach((obs: FlowObserved, id: string): void => {
      const settled: FlowRecord | undefined = this.flows.get(id);
      if (settled === undefined) return;
      if (acceptUp && obs.upload > settled.upload) settled.upload = obs.upload;
      if (acceptDown && obs.download > settled.download) settled.download = obs.download;
    });
    // 名称仅作显示缓存；归因与导出键始终是稳定的 core.profileId。
    const nameRejected: boolean = core.profileId.length > 0 && core.profileName.length > TRAFFIC_MAX_PROFILE_NAME_LENGTH;
    if (profileKeyOk && core.profileName.length > 0 && core.profileName.length <= TRAFFIC_MAX_PROFILE_NAME_LENGTH &&
      this.doc.profileNames[core.profileId] !== core.profileName) {
      this.doc.profileNames[core.profileId] = core.profileName;
      this.dirtyNames.add(core.profileId);
    }
    if (historyOk) {
      const retained: Map<string, FlowRecord> = new Map<string, FlowRecord>();
      observed.forEach((obs: FlowObserved, id: string): void => {
        const r: FlowRecord | undefined = this.flows.get(id);
        if (r !== undefined) retained.set(id, r);
      });
      this.flows = retained;
    }
    this.baselineUp = rawUp;
    this.baselineDown = rawDown;
    this.doc.lastSyncAt = windowStart;
    this.lastSampleError = this.quotaExhausted ? TRAFFIC_ERROR_BYTE_QUOTA :
      ((acceptUp && acceptDown) ? ((keyRejected || nameRejected) ? TRAFFIC_ERROR_NODE_KEY_REJECTED : '') : 'TRAFFIC_COUNTER_MISMATCH');
    this.historyError = historyError;
    this.docRevision += 1;
    this.dirty = true;
    this.publish();
  }

  /** 单写者串行落盘；仅从内存移除已提交样本。强制模式用于导出，等待并追赶采样期间新增的脏数据。 */
  async flush(force: boolean = false): Promise<void> {
    if (!this.loaded || this.store === null || this.maintenance) return;
    if (this.activeWrite !== null) {
      const running: Promise<void> = this.activeWrite;
      await running;
      if (force && this.dirty && this.loaded && this.store !== null && !this.maintenance) await this.flush(true);
      return;
    }
    if (!this.dirty) return;
    this.writeBusy = true;
    this.writeFollowup = false;
    const task: Promise<void> = this.performFlush();
    this.activeWrite = task;
    let again: boolean = false;
    try {
      await task;
    } finally {
      if (this.activeWrite === task) {
        this.activeWrite = null;
        this.writeBusy = false;
        again = this.writeFollowup;
        this.writeFollowup = false;
      }
    }
    if (again && this.dirty && this.loaded && this.store !== null && !this.maintenance) {
      if (force) await this.flush(true); else void this.flush(false);
    }
  }

  private async performFlush(): Promise<void> {
    const store: DesktopTrafficStore | null = this.store;
    if (store === null) return;
    const capturedRevision: number = this.docRevision;
    const capturedSamples: TrafficStoreSampleRow[] = this.pendingSamples.map((row: TrafficStoreSampleRow): TrafficStoreSampleRow => copyStoreSample(row));
    // 写前交换脏集：采样/滚桶可继续往新集合记变更；旧集合只作为本次绝对行快照的来源。
    const capturedBuckets: Map<string, TrafficBucket> = this.dirtyBuckets;
    const capturedNames: Set<string> = this.dirtyNames;
    const capturedRemoved: Set<string> = this.removedBucketIds;
    this.dirtyBuckets = new Map<string, TrafficBucket>();
    this.dirtyNames = new Set<string>();
    this.removedBucketIds = new Set<string>();
    let committed: boolean = false;
    try {
      // 内存中只取本次变更桶引用、脏名称和墓碑；不深拷贝全量账本，也不全量重写历史表。
      const commit: TrafficStoreIncremental = this.toStoreIncremental(capturedBuckets, capturedNames, capturedRemoved, capturedSamples);
      // 聚合绝对行、墓碑与幂等样本在同一 IMMEDIATE 事务提交；中途采样的新脏集仍留在内存中等待追赶。
      await store.appendIncremental(commit);
      committed = true;
      this.pendingSamples.splice(0, capturedSamples.length);
      if (capturedRevision === this.docRevision) this.dirty = false;
      this.writeFollowup = capturedRevision !== this.docRevision && this.dirty;
      const recovered: boolean = this.storageError.length > 0;
      this.storageError = '';
      this.lastWriteAt = Date.now();
      if (recovered) this.publish();
    } catch (e) {
      // 磁盘或校验失败时内存账本、全部待写样本、脏行与墓碑均保留；下一轮重试，不伪报已保存。
      this.storageError = errorText(e);
      this.writeFollowup = false;
      this.lastWriteAt = Date.now();
      this.dirty = true;
      console.warn('[DesktopTrafficLedger] persist failed: ' + this.storageError);
      this.publish();
    } finally {
      if (!committed) {
        // 失败只并回未被更新版本替换的旧脏行；新集合优先，避免回退较新的内存快照或抹掉新墓碑。
        capturedBuckets.forEach((bucket: TrafficBucket, id: string): void => {
          if (!this.dirtyBuckets.has(id) && !this.removedBucketIds.has(id)) this.dirtyBuckets.set(id, bucket);
        });
        this.dirtyNames.forEach((id: string): void => { capturedNames.add(id); });
        this.dirtyNames = capturedNames;
        this.removedBucketIds.forEach((id: string): void => { capturedRemoved.add(id); });
        this.removedBucketIds = capturedRemoved;
      }
    }
  }

  /** 旧 JSON 仅作为已迁移的备份移除；失败只提示，不回滚已成功提交的 RDB。 */
  private async cleanupLegacy(): Promise<void> {
    try {
      const path: string = this.ledgerPath();
      if (await fileIo.access(path)) await fileIo.unlink(path);
      const hadNotice: boolean = this.storageNotice.length > 0;
      this.storageNotice = '';
      if (hadNotice && this.loaded) this.publish();
    } catch (e) {
      this.storageNotice = 'TRAFFIC_LEGACY_CLEANUP_FAILED: ' + errorText(e);
      console.warn('[DesktopTrafficLedger] legacy cleanup failed: ' + this.storageNotice);
      if (this.loaded) this.publish();
    }
  }

  /** 全量替换成功后旧脏集已没有意义；活动写已在 maintenance 进门处等待结束。 */
  private clearIncrementalTracking(): void {
    this.dirtyBuckets.clear();
    this.dirtyNames.clear();
    this.removedBucketIds.clear();
  }

  private finishMaintenance(): void {
    this.maintenance = false;
    const waiters = this.maintenanceWaiters;
    this.maintenanceWaiters = [];
    for (const resolve of waiters) resolve();
    if (!this.stopping && this.isCoreSampling(desktopCore.state())) void this.sampleNow();
  }

  /** 清理仅针对本应用 RDB 账本；在一个事务内清空全部聚合、分项、名称与样本并重设锚点。 */
  async clearHistory(): Promise<void> {
    if (!this.loaded || this.store === null) throw new Error('TRAFFIC_LEDGER_NOT_LOADED');
    if (this.maintenance || this.stopping) throw new Error('TRAFFIC_LEDGER_BUSY');
    this.maintenance = true;
    try {
      while (this.activeWrite !== null) {
        const running: Promise<void> = this.activeWrite;
        await running;
      }
      const store: DesktopTrafficStore | null = this.store;
      if (store === null) throw new Error('TRAFFIC_LEDGER_NOT_LOADED');
      const resetAt: number = Date.now();
      try {
        await store.clearAndReset(this.doc.v, resetAt);
      } catch (e) {
        this.storageError = errorText(e);
        this.publish();
        throw new Error(this.storageError);
      }
      this.doc = trafficFreshDocument(resetAt);
      this.pendingSamples = [];
      this.clearIncrementalTracking();
      this.quotaExhausted = false;
      this.docRevision += 1;
      this.dirty = false;
      this.writeFollowup = false;
      this.lastWriteAt = Date.now();
      this.lastSampleError = '';
      this.historyError = '';
      this.storageError = '';
      this.resetFlowTracking();
      this.publish();
      await this.cleanupLegacy();
    } finally {
      this.finishMaintenance();
    }
  }

  /** 按完整本地日期区间删除记录；保留其它日期、配置历史及数据库事务保证。 */
  async clearDateRange(fromMs: number, toMs: number): Promise<void> {
    if (!Number.isSafeInteger(fromMs) || !Number.isSafeInteger(toMs) || fromMs <= 0 || toMs <= fromMs ||
      fromMs !== trafficDayFloor(fromMs) || toMs !== trafficDayFloor(toMs)) throw new Error('TRAFFIC_DATE_RANGE_INVALID');
    if (!this.loaded || this.store === null) throw new Error('TRAFFIC_LEDGER_NOT_LOADED');
    if (this.maintenance || this.stopping) throw new Error('TRAFFIC_LEDGER_BUSY');
    this.maintenance = true;
    try {
      while (this.activeWrite !== null) await this.activeWrite;
      const store = this.store;
      if (store === null) throw new Error('TRAFFIC_LEDGER_NOT_LOADED');
      const next = trafficCloneDocument(this.doc);
      next.hourly = next.hourly.filter((b: TrafficBucket): boolean => b.start < fromMs || b.start >= toMs);
      next.daily = next.daily.filter((b: TrafficBucket): boolean => b.start < fromMs || b.start >= toMs);
      const pending = this.pendingSamples.filter((row: TrafficStoreSampleRow): boolean =>
        row.sampledAt < fromMs || row.sampledAt >= toMs);
      await store.replaceSnapshot(this.toStoreCommit(next, pending), false, fromMs, toMs);
      this.doc = next;
      this.pendingSamples = [];
      this.clearIncrementalTracking();
      this.quotaExhausted = this.hasSaturatedBucket();
      this.docRevision += 1;
      this.dirty = false;
      this.lastWriteAt = Date.now();
      this.storageError = '';
      // 重设采样锚点，旧连接累计不得回填被删除区间。
      this.resetFlowTracking();
      this.publish();
    } catch (e) {
      this.storageError = errorText(e);
      this.publish();
      throw new Error(this.storageError);
    } finally {
      this.finishMaintenance();
    }
  }

  /** 导入经严格校验的导出信封/旧账本，并用一次事务整体替换聚合表与审计样本；不触碰内核与其它账本。 */
  async importSnapshot(uri: string): Promise<TrafficImportResult> {
    if (!this.loaded || this.store === null) throw new Error('TRAFFIC_LEDGER_NOT_LOADED');
    if (uri.length === 0) throw new Error('TRAFFIC_IMPORT_NO_SOURCE');
    if (this.maintenance || this.stopping) throw new Error('TRAFFIC_LEDGER_BUSY');
    let text: string;
    try { text = await readSelectedTrafficJson(uri); }
    catch (e) {
      const reason: string = errorText(e);
      if (reason === 'TRAFFIC_IMPORT_TOO_LARGE') throw new Error(reason);
      throw new Error('TRAFFIC_IMPORT_READ_FAILED: ' + reason);
    }
    let imported: DesktopTrafficDocument = parseImportDocument(text);
    if (this.maintenance || this.stopping || this.context === null) throw new Error('TRAFFIC_LEDGER_BUSY');
    this.maintenance = true;
    try {
      while (this.activeWrite !== null) {
        const running: Promise<void> = this.activeWrite;
        await running;
      }
      const store: DesktopTrafficStore | null = this.store;
      if (store === null) throw new Error('TRAFFIC_LEDGER_NOT_LOADED');
      const commit: TrafficStoreCommit = this.toStoreCommit(imported, []);
      try {
        await store.replaceSnapshot(commit, true);
      } catch (e) {
        this.storageError = errorText(e);
        this.publish();
        throw new Error(this.storageError);
      }
      this.doc = imported;
      this.pendingSamples = [];
      this.clearIncrementalTracking();
      this.quotaExhausted = this.hasSaturatedBucket();
      this.docRevision += 1;
      this.dirty = false;
      this.writeFollowup = false;
      this.lastWriteAt = Date.now();
      this.lastSampleError = '';
      this.historyError = '';
      this.storageError = '';
      this.resetFlowTracking();
      this.publish();
      const totals: TrafficRangeTotals = trafficRangeTotals(imported, 0, Number.MAX_SAFE_INTEGER);
      return {
        bucketCount: imported.hourly.length + imported.daily.length,
        upload: totals.upload, download: totals.download
      };
    } finally {
      this.finishMaintenance();
    }
  }

  /** 将已确认落盘的完整账本写到用户通过系统文件选择器指定的 URI；返回实际写入的 UTF-8 字节数。 */
  async exportSnapshot(uri: string): Promise<number> {
    if (!this.loaded || this.store === null) throw new Error('TRAFFIC_LEDGER_NOT_LOADED');
    if (uri.length === 0) throw new Error('TRAFFIC_EXPORT_NO_TARGET');
    if (this.maintenance || this.stopping) throw new Error('TRAFFIC_LEDGER_BUSY');
    if (this.dirty) await this.flush(true);
    if (this.dirty) throw new Error(this.storageError.length > 0 ? this.storageError : 'TRAFFIC_LEDGER_NOT_PERSISTED');
    if (this.maintenance || this.stopping) throw new Error('TRAFFIC_LEDGER_BUSY');
    const envelope: DesktopTrafficExportEnvelope = {
      format: TRAFFIC_EXPORT_FORMAT, exportedAt: Date.now(), ledger: trafficCloneDocument(this.doc)
    };
    let bytes: Uint8Array;
    try { bytes = new util.TextEncoder().encodeInto(JSON.stringify(envelope)); }
    catch (e) { throw new Error('TRAFFIC_EXPORT_ENCODE_FAILED: ' + errorText(e)); }
    let file: fileIo.File | null = null;
    try {
      file = await fileIo.open(uri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      let offset: number = 0;
      while (offset < bytes.length) {
        const part: Uint8Array = bytes.slice(offset, Math.min(offset + 256 * 1024, bytes.length));
        const written: number = await fileIo.write(file.fd, part.buffer as ArrayBuffer);
        if (written <= 0 || written > part.length) throw new Error('short write');
        offset += written;
      }
      await fileIo.fsync(file.fd);
      return bytes.length;
    } catch (e) {
      throw new Error('TRAFFIC_EXPORT_WRITE_FAILED: ' + errorText(e));
    } finally {
      if (file !== null) {
        try { await fileIo.close(file); } catch (closeError) { console.warn('[DesktopTrafficLedger] close export: ' + errorText(closeError)); }
      }
    }
  }
}

export const desktopTrafficLedger: DesktopTrafficLedgerService = DesktopTrafficLedgerService.getInstance();
