import { describe, it, expect } from '@ohos/hypium';
import {
  batchHealthCheckTimeoutMs,
  ConnectionListStore,
  DelayTestBook,
  DELAY_FAIR_MS,
  DELAY_GOOD_MS,
  DELAY_STALE_AFTER_MS,
  KERNEL_DELAY_BATCH_SIZE,
  KERNEL_DELAY_TIMEOUT_MS,
  parseChangeProxyResult,
  parseConnections,
  parseRequestHistory,
  readBatchDelayValues,
  readDelayValue,
  REQUEST_HISTORY_KERNEL_LIMIT,
  REQUEST_HISTORY_PAGE_SIZE,
  RequestHistoryStore,
  resolveDelayDisplay,
  singleDelayProbeTimeoutMs
} from '../main/ets/viewmodel/ProxyViewModel';
import {
  HOME_PROFILE_NAME_INTERVAL_MS,
  HOME_PROXY_INFO_INTERVAL_MS,
  keepLastNonEmpty,
  ProxyInfoCache,
  shouldRefreshThrottled
} from '../main/ets/viewmodel/HomeViewModel';

// 纯逻辑单测：不导入页面、不启动内核、不依赖 RPC。所有夹具均为合成数据。

function expectThrows(action: () => void, keyword: string): void {
  let message = '';
  try {
    action();
  } catch (error) {
    message = (error as Error).message;
  }
  expect(message.length > 0).assertTrue();
  expect(message.indexOf(keyword) >= 0).assertTrue();
}

function expectNoThrow(action: () => void): void {
  let thrown = false;
  try {
    action();
  } catch (error) {
    thrown = true;
  }
  expect(thrown).assertFalse();
}

/** 定长数组断言：ArkTS 对裸数组字面量的类型推断不可靠，这里逐项比较。 */
function expectArray(values: number[], expected: number[]): void {
  expect(values.length).assertEqual(expected.length);
  for (let i = 0; i < expected.length; i++) {
    expect(values[i]).assertEqual(expected[i]);
  }
}

/** 合成一条内核请求记录 JSON（只含断言用字段）。 */
function requestItem(id: string): string {
  return '{"id":"' + id + '","upload":1,"download":2,"chains":[],"rule":"MATCH","rulePayload":""}';
}

function requestList(ids: string[]): string {
  const items: string[] = [];
  ids.forEach((id: string) => items.push(requestItem(id)));
  return '[' + items.join(',') + ']';
}

/** 生成 r0..rN-1 的请求记录数组（追加顺序：旧 -> 新），用于验证 1000 条上限。 */
function manyRequests(count: number): string {
  const items: string[] = [];
  for (let i = 0; i < count; i++) {
    items.push(requestItem('r' + i));
  }
  return '[' + items.join(',') + ']';
}

function connectionsJson(ids: string[], uploadTotal: number, downloadTotal: number): string {
  const items: string[] = [];
  ids.forEach((id: string) => items.push('{"id":"' + id + '"}'));
  return '{"connections":[' + items.join(',') + '],"uploadTotal":' + uploadTotal +
    ',"downloadTotal":' + downloadTotal + '}';
}

export default function toolsRequestsTests(): void {
  describe('ChangeProxyResult', () => {
    // 内核成功返回空串（VpnAbility 转成 {"status":"ok"}）；明确 ok/success 才算成功。
    it('acceptsEmptyAndExplicitOk', 0, () => {
      expectNoThrow(() => parseChangeProxyResult(''));
      expectNoThrow(() => parseChangeProxyResult('   '));
      expectNoThrow(() => parseChangeProxyResult('ok'));
      expectNoThrow(() => parseChangeProxyResult('success'));
      expectNoThrow(() => parseChangeProxyResult('{"status":"ok"}'));
      expectNoThrow(() => parseChangeProxyResult('{"status":"success"}'));
    });

    // 失败必须抛错，调用方据此不清本地 selection、不提示“已选择”。
    it('rejectsErrorStatusAndKeepsDetail', 0, () => {
      expectThrows(() => parseChangeProxyResult('{"status":"error","error":"group not found"}'), 'group not found');
      expectThrows(() => parseChangeProxyResult('{"status":"failed","message":"proxy not exist"}'), 'proxy not exist');
      // status 缺失且无详情时给出可诊断的兜底文案。
      expectThrows(() => parseChangeProxyResult('{"foo":"bar"}'), '内核未确认切换结果');
    });

    it('rejectsUnparseableAndNonObjectPayload', 0, () => {
      expectThrows(() => parseChangeProxyResult('not-json'), '无法解析');
      expectThrows(() => parseChangeProxyResult('123'), '异常');
      expectThrows(() => parseChangeProxyResult('null'), '异常');
      expectThrows(() => parseChangeProxyResult('[]'), '内核未确认切换结果');
    });
  });

  describe('DelayProbe', () => {
    // 客户端超时必须宽于内核真实超时，否则会先于内核误报超时。
    it('clientTimeoutCoversKernelTimeout', 0, () => {
      expect(singleDelayProbeTimeoutMs() > KERNEL_DELAY_TIMEOUT_MS).assertTrue();
      expect(singleDelayProbeTimeoutMs()).assertEqual(KERNEL_DELAY_TIMEOUT_MS + 3000);
      expect(KERNEL_DELAY_BATCH_SIZE).assertEqual(8);
    });

    // 批量超时按 VpnAbility 的 8 节点一批串行计算，节点越多批次越多。
    it('batchTimeoutScalesWithBatches', 0, () => {
      expect(batchHealthCheckTimeoutMs(0)).assertEqual(9500);
      expect(batchHealthCheckTimeoutMs(1)).assertEqual(9500);
      expect(batchHealthCheckTimeoutMs(8)).assertEqual(9500);
      expect(batchHealthCheckTimeoutMs(9)).assertEqual(16000);
      expect(batchHealthCheckTimeoutMs(16)).assertEqual(16000);
      expect(batchHealthCheckTimeoutMs(17)).assertEqual(22500);
      expect(batchHealthCheckTimeoutMs(9) > batchHealthCheckTimeoutMs(8)).assertTrue();
    });

    it('readDelayValueAcceptsValueOrDelayAndTimesOutOtherwise', 0, () => {
      expect(readDelayValue('{"value":120}')).assertEqual(120);
      expect(readDelayValue('{"delay":80}')).assertEqual(80);
      expect(readDelayValue('{"value":0,"delay":200}')).assertEqual(200);
      expect(readDelayValue('{"value":0}')).assertEqual(-1);
      expect(readDelayValue('{"delay":-1}')).assertEqual(-1);
      expect(readDelayValue('{}')).assertEqual(-1);
      expect(readDelayValue('not-json')).assertEqual(-1);
    });

    // 批量结果长度固定；缺失/非法一律 -1，绝不能把 undefined 当有效值。
    it('readBatchDelayValuesKeepsLengthAndFillsTimeouts', 0, () => {
      // 期望 0 条时返回空数组（长度即可判定，避免对数组做对象相等断言）。
      expect(readBatchDelayValues('[]', 0).length).assertEqual(0);
      expectArray(readBatchDelayValues('[]', 3), [-1, -1, -1]);
      expectArray(readBatchDelayValues('[{"value":10},{"delay":20}]', 4), [10, 20, -1, -1]);
      expectArray(readBatchDelayValues('not-json', 2), [-1, -1]);
      expectArray(readBatchDelayValues('{"value":1}', 2), [-1, -1]);
    });

    // VpnAbility 可能把批量元素原样透传成 JSON 字符串，需要二次解析。
    it('readBatchDelayValuesParsesNestedJsonStrings', 0, () => {
      const raw = '["{\\"value\\":11}","{\\"delay\\":22}","{}","bad"]';
      expectArray(readBatchDelayValues(raw, 4), [11, 22, -1, -1]);
    });

    // 测速中 > 本地结果 > 内核 history；过期结果只能 stale，不能伪装成新结果。
    it('resolveDelayDisplayPriorityAndStaleness', 0, () => {
      const now = 1000000;
      expect(resolveDelayDisplay({ testing: true, localDelay: 100, now: now }).state).assertEqual('testing');

      const freshLocal = resolveDelayDisplay({ testing: false, localDelay: 100, localAt: now - 1000, now: now });
      expect(freshLocal.state).assertEqual('fresh');
      expect(freshLocal.value).assertEqual(100);

      const staleLocal = resolveDelayDisplay({
        testing: false, localDelay: 100, localAt: now - DELAY_STALE_AFTER_MS - 1, now: now
      });
      expect(staleLocal.state).assertEqual('stale');
      expect(staleLocal.value).assertEqual(100);

      // 恰好 5 分钟仍算新鲜，超过 1ms 才算旧。
      expect(resolveDelayDisplay({
        testing: false, localDelay: 100, localAt: now - DELAY_STALE_AFTER_MS, now: now
      }).state).assertEqual('fresh');
      expect(resolveDelayDisplay({ testing: false, localDelay: -1, now: now }).state).assertEqual('timeout');

      // 本地无结果时回落内核 history；history 时间缺失无法证明新鲜，按 stale。
      expect(resolveDelayDisplay({
        testing: false, historyDelay: 150, historyTime: now - 1000, now: now
      }).state).assertEqual('fresh');
      expect(resolveDelayDisplay({ testing: false, historyDelay: 150, now: now }).state).assertEqual('stale');
      expect(resolveDelayDisplay({ testing: false, historyDelay: -1, now: now }).state).assertEqual('timeout');

      expect(resolveDelayDisplay({ testing: false, now: now }).state).assertEqual('unknown');
    });

    // 并发/晚到响应：旧 token 不能覆盖新 token 的结果，也不能提前结束新请求的测速态。
    it('delayTestBookRejectsStaleResponses', 0, () => {
      const book = new DelayTestBook();
      const first = book.begin('a');
      const second = book.begin('a');
      expect(book.isTesting('a')).assertTrue();
      expect(book.finish('a', first, 100)).assertFalse();
      // 旧响应被丢弃后，新请求仍在测速中。
      expect(book.isTesting('a')).assertTrue();
      expect(book.finish('a', second, 200)).assertTrue();
      expect(book.isTesting('a')).assertFalse();
      expect(book.lastValue('a')).assertEqual(200);
      // 已采纳更新的结果后，更旧的响应不得再覆盖。
      expect(book.finish('a', first, 50)).assertFalse();
      expect(book.lastValue('a')).assertEqual(200);
    });

    it('delayTestBookBatchAndFailureRepresentation', 0, () => {
      const book = new DelayTestBook();
      const token = book.beginMany(['n1', 'n2']);
      expect(book.isTesting('n1')).assertTrue();
      expect(book.isTesting('n2')).assertTrue();
      expect(book.finish('n1', token, 111)).assertTrue();
      expect(book.isTesting('n2')).assertTrue();
      // 批量中的超时必须落成 -1，不能保留 0/undefined。
      expect(book.finish('n2', token, -1)).assertTrue();
      expect(book.lastValue('n2')).assertEqual(-1);
      expect(book.isTesting('n2')).assertFalse();
      book.reset();
      expect(book.isTesting('n1')).assertFalse();
      expect(book.lastValue('n1')).assertEqual(-1);
    });
  });

  describe('RequestHistoryStore', () => {
    it('parsesNewestFirstAndCapsAtKernelLimit', 0, () => {
      expectThrows(() => parseRequestHistory(''), '内核未返回请求记录');
      expectThrows(() => parseRequestHistory('EOF'), '内核未返回请求记录');
      expectThrows(() => parseRequestHistory('{}'), '不是数组');
      expectThrows(() => parseRequestHistory('bad-json'), '无法解析');

      const two = parseRequestHistory(requestList(['old', 'new']));
      expect(two.length).assertEqual(2);
      expect(two[0].id).assertEqual('new');
      expect(two[1].id).assertEqual('old');

      const capped = parseRequestHistory(manyRequests(REQUEST_HISTORY_KERNEL_LIMIT + 5));
      expect(capped.length).assertEqual(REQUEST_HISTORY_KERNEL_LIMIT);
      expect(capped[0].id).assertEqual('r' + (REQUEST_HISTORY_KERNEL_LIMIT + 4));
      expect(capped[capped.length - 1].id).assertEqual('r5');
    });

    it('loadResetsPaginationAndPaginatesByPageSize', 0, () => {
      const store = new RequestHistoryStore();
      expect(store.beginLoad()).assertTrue();
      // 首次加载后再 beginLoad 会被忽略，避免重复请求。
      expect(store.beginLoad()).assertFalse();
      const ids: string[] = [];
      for (let i = 0; i < 250; i++) {
        ids.push('r' + i);
      }
      store.applyLoad(requestList(ids), 1000);
      expect(store.state.loaded).assertTrue();
      expect(store.state.loading).assertFalse();
      expect(store.state.total).assertEqual(250);
      expect(store.state.visible).assertEqual(REQUEST_HISTORY_PAGE_SIZE);
      expect(store.visibleRecords().length).assertEqual(REQUEST_HISTORY_PAGE_SIZE);
      expect(store.hasMore()).assertTrue();
      store.showMore();
      expect(store.visibleRecords().length).assertEqual(REQUEST_HISTORY_PAGE_SIZE * 2);
      store.showMore();
      expect(store.visibleRecords().length).assertEqual(250);
      expect(store.hasMore()).assertFalse();
    });

    // 刷新失败/短错：保留上次列表，只标 stale；不能把“无记录”当结论。
    it('failureKeepsLastRecordsAndMarksStale', 0, () => {
      const store = new RequestHistoryStore();
      store.beginLoad();
      store.applyLoad(requestList(['a', 'b', 'c']), 1000);
      const successAt = store.state.lastSuccessAt;
      store.beginLoad();
      expectThrows(() => store.applyLoad('short', 2000), '无法解析');
      store.failLoad('读取请求记录失败: rpc timeout');
      expect(store.state.records.length).assertEqual(3);
      expect(store.state.total).assertEqual(3);
      expect(store.state.loaded).assertTrue();
      expect(store.state.stale).assertTrue();
      expect(store.state.error.indexOf('rpc timeout') >= 0).assertTrue();
      // 失败不清空、不伪造新的成功时间。
      expect(store.state.lastSuccessAt).assertEqual(successAt);
      expect(store.visibleRecords().length).assertEqual(3);
    });

    it('failureBeforeAnySuccessIsNotReportedAsEmptyList', 0, () => {
      const store = new RequestHistoryStore();
      store.beginLoad();
      store.failLoad('内核未连接');
      expect(store.state.loaded).assertFalse();
      expect(store.state.stale).assertFalse();
      expect(store.state.records.length).assertEqual(0);
      expect(store.state.error).assertEqual('内核未连接');
      expect(store.state.loading).assertFalse();
    });

    // 清空只能来自用户显式操作成功（markCleared），刷新失败不会走到这里。
    it('isClearedOnlyByExplicitMarkCleared', 0, () => {
      const store = new RequestHistoryStore();
      store.beginLoad();
      store.applyLoad(requestList(['a']), 1000);
      store.markCleared(2000);
      expect(store.state.records.length).assertEqual(0);
      expect(store.state.total).assertEqual(0);
      expect(store.state.loaded).assertTrue();
      expect(store.state.stale).assertFalse();
      expect(store.state.lastSuccessAt).assertEqual(2000);
    });
  });

  describe('ConnectionListStore', () => {
    it('parsesSnapshotAndToleratesBareArray', 0, () => {
      const snapshot = parseConnections(connectionsJson(['c1', 'c2'], 10, 20));
      expect(snapshot.connections.length).assertEqual(2);
      expect(snapshot.uploadTotal).assertEqual(10);
      expect(snapshot.downloadTotal).assertEqual(20);

      const bare = parseConnections('[{"id":"c1"}]');
      expect(bare.connections.length).assertEqual(1);
      expect(bare.uploadTotal).assertEqual(0);

      expectThrows(() => parseConnections(''), '内核未返回连接列表');
      expectThrows(() => parseConnections('{"connections":1}'), '缺少 connections');
      expectThrows(() => parseConnections('{}'), '缺少 connections');
      expectThrows(() => parseConnections('bad-json'), '无法解析');
    });

    // 刷新失败/内核未连接：连接数与列表归零是错误行为，必须保留上次快照。
    it('failureKeepsLastConnectionsAndCounts', 0, () => {
      const store = new ConnectionListStore();
      store.beginLoad();
      store.applySnapshot(connectionsJson(['c1', 'c2', 'c3'], 100, 200), 1000);
      store.beginLoad();
      store.failLoad('连接列表刷新失败: rpc error');
      expect(store.connectionCount()).assertEqual(3);
      expect(store.state.uploadTotal).assertEqual(100);
      expect(store.state.downloadTotal).assertEqual(200);
      expect(store.state.loaded).assertTrue();
      expect(store.state.stale).assertTrue();
      expect(store.state.error.indexOf('rpc error') >= 0).assertTrue();

      // 从未成功过时不能伪造成“0 条连接已加载”。
      const fresh = new ConnectionListStore();
      fresh.beginLoad();
      fresh.failLoad('内核未连接');
      expect(fresh.state.loaded).assertFalse();
      expect(fresh.state.stale).assertFalse();
      expect(fresh.connectionCount()).assertEqual(0);
    });

    // 单条关闭成功只影响该条；显式关闭全部才允许清空。
    it('removeOneAndMarkClearedOnlyOnSuccess', 0, () => {
      const store = new ConnectionListStore();
      store.applySnapshot(connectionsJson(['c1', 'c2'], 5, 6), 1000);
      expect(store.removeOne('c1')).assertTrue();
      expect(store.connectionCount()).assertEqual(1);
      expect(store.state.connections[0].id).assertEqual('c2');
      expect(store.removeOne('missing')).assertFalse();
      expect(store.connectionCount()).assertEqual(1);
      store.markCleared(2000);
      expect(store.connectionCount()).assertEqual(0);
      expect(store.state.uploadTotal).assertEqual(0);
      expect(store.state.loaded).assertTrue();
      expect(store.state.stale).assertFalse();
    });
  });

  describe('HomeProxyRefreshRetention', () => {
    it('throttlesHighFrequencyRefreshButAllowsFirstAndClockRollback', 0, () => {
      expect(HOME_PROXY_INFO_INTERVAL_MS).assertEqual(5000);
      expect(HOME_PROFILE_NAME_INTERVAL_MS).assertEqual(5000);
      expect(shouldRefreshThrottled(1000, 0, 5000)).assertTrue();
      expect(shouldRefreshThrottled(1000, 999, 5000)).assertFalse();
      expect(shouldRefreshThrottled(1000, 500, 5000)).assertFalse();
      expect(shouldRefreshThrottled(6000, 1000, 5000)).assertTrue();
      // 系统时间回拨时允许刷新一次，重建基线。
      expect(shouldRefreshThrottled(100, 1000, 5000)).assertTrue();
    });

    it('keepsLastNonEmptyValueOnTransientEmpty', 0, () => {
      expect(keepLastNonEmpty('node-a', '')).assertEqual('node-a');
      expect(keepLastNonEmpty('node-a', 'node-b')).assertEqual('node-b');
      expect(keepLastNonEmpty('', '')).assertEqual('');
    });

    // 查询失败/内核暂时返回空节点：保留上次节点与版本，只标记 stale/error。
    it('cacheRetainsLastNodeOnFailureAndEmptySuccess', 0, () => {
      const cache = new ProxyInfoCache();
      expect(cache.snapshot().currentNode).assertEqual('');
      expect(cache.isStale()).assertFalse();

      cache.applySuccess('node-a', 'v1', 1000);
      expect(cache.snapshot().currentNode).assertEqual('node-a');
      expect(cache.snapshot().version).assertEqual('v1');
      expect(cache.successAt()).assertEqual(1000);
      expect(cache.isStale()).assertFalse();

      cache.applyFailure('rpc 失败');
      expect(cache.snapshot().currentNode).assertEqual('node-a');
      expect(cache.snapshot().version).assertEqual('v1');
      expect(cache.isStale()).assertTrue();
      expect(cache.lastError()).assertEqual('rpc 失败');

      // 成功但节点为空：保留旧节点、清掉错误，同时标记 stale。
      cache.applySuccess('', '', 2000);
      expect(cache.snapshot().currentNode).assertEqual('node-a');
      expect(cache.snapshot().version).assertEqual('v1');
      expect(cache.isStale()).assertTrue();
      expect(cache.lastError()).assertEqual('');
      expect(cache.successAt()).assertEqual(2000);

      cache.applySuccess('node-b', 'v2', 3000);
      expect(cache.snapshot().currentNode).assertEqual('node-b');
      expect(cache.isStale()).assertFalse();

      cache.reset();
      expect(cache.snapshot().currentNode).assertEqual('');
      expect(cache.successAt()).assertEqual(0);
      expect(cache.isStale()).assertFalse();
    });
  });

  describe('SharedDelayThresholds', () => {
    // 代理页与首页共用阈值，避免两处各写一套导致颜色/语义漂移。
    it('thresholdsMatchHomeSectionContract', 0, () => {
      expect(DELAY_GOOD_MS).assertEqual(280);
      expect(DELAY_FAIR_MS).assertEqual(660);
      expect(DELAY_FAIR_MS > DELAY_GOOD_MS).assertTrue();
      expect(DELAY_STALE_AFTER_MS).assertEqual(300000);
    });
  });
}
