import { describe, it, expect } from '@ohos/hypium';
import {
  APP_ATTRIBUTION_UNAVAILABLE_REASON,
  SESSION_ANCHOR_VERSION,
  TRAFFIC_MAX_CLOSED_GROUPS,
  TRAFFIC_UNKNOWN_EGRESS,
  TRAFFIC_UNKNOWN_RULE,
  SessionAnchor,
  TrafficSessionLedger,
  aggregateTrafficFlows,
  flowSampleFromConnection,
  mergeTrafficGroupMaps,
  resolveSessionAnchor,
  trafficEpochSecOf,
  trafficEgressOf,
  trafficRuleOf,
  trafficSessionIdOf
} from '../main/ets/models/Common';
import { ConnectionInfo } from '../main/ets/models/Connection';
import { FlowSample } from '../main/ets/models/Common';

// 合成流量单测：与 Go 侧 trafficstats 包同语义覆盖。
// 短关闭连接、DIRECT、链式（多跳只计一次）、多规则、未知归因、
// 重连不重复计数、无活跃会话的字节总数、会话边界（Reset）、账本有界。
// 全部使用合成数据，不读个人配置，不触网。

function makeConn(id: string, chains: string[], rule: string,
  up: number, down: number, process: string = ''): ConnectionInfo {
  return {
    id,
    metadata: {
      network: 'tcp', type: 'Tun', sourceIP: '198.18.0.2', destinationIP: '1.1.1.1',
      sourcePort: '1234', destinationPort: '443', inboundName: '', inboundUser: '',
      host: 'example.com', dnsMode: '', process, processPath: '',
      specialProxy: '', remoteDestination: '', sniffHost: ''
    },
    upload: up, download: down, start: '2026-01-01T00:00:00Z',
    chains, rule, rulePayload: ''
  };
}

// m01272 锚点测试的合成常量与构造器（顶层，避免嵌套函数声明）。
const ANCHOR_T0: number = 1700000000000;
function makeAnchor(startedAtMs: number, startUp: number, startDown: number): SessionAnchor {
  return {
    v: SESSION_ANCHOR_VERSION,
    sessionId: 'cfg@' + startedAtMs,
    profileId: 'cfg',
    startedAtMs: startedAtMs,
    startUp: startUp,
    startDown: startDown
  };
}

export default function trafficStatsTest() {
  describe('TrafficStats', () => {
    it('extractsRealEgress', 0, () => {
      expect(trafficEgressOf(['DIRECT'])).assertEqual('DIRECT');
      expect(trafficEgressOf(['Selector', 'hk-01'])).assertEqual('hk-01');
      expect(trafficEgressOf([])).assertEqual(TRAFFIC_UNKNOWN_EGRESS);
      expect(trafficRuleOf('')).assertEqual(TRAFFIC_UNKNOWN_RULE);
      expect(trafficRuleOf('GeoIP')).assertEqual('GeoIP');
    });

    it('countsChainedFlowOnce', 0, () => {
      const samples = [
        flowSampleFromConnection(makeConn('a', ['DIRECT'], 'DomainSuffix', 100, 200)),
        // 多跳链：单条 Tracker 累计值，只计一次，不按跳数放大。
        flowSampleFromConnection(makeConn('b', ['Selector', 'hk-01'], 'GeoIP', 300, 400))
      ];
      const b = aggregateTrafficFlows(samples);
      expect(b.byEgress['DIRECT'].upload).assertEqual(100);
      expect(b.byEgress['hk-01'].download).assertEqual(400);
      expect(b.byEgress['hk-01'].flows).assertEqual(1);
      expect(b.byRule['DomainSuffix'].flows).assertEqual(1);
      expect(b.byRule['GeoIP'].flows).assertEqual(1);
      expect(b.totalFlows).assertEqual(2);
    });

    it('splitsUnknownAttribution', 0, () => {
      const samples = [
        flowSampleFromConnection(makeConn('a', ['DIRECT'], '', 10, 20)),
        flowSampleFromConnection(makeConn('b', [], 'Match', 30, 40, 'com.example.app'))
      ];
      const b = aggregateTrafficFlows(samples);
      expect(b.byRule[TRAFFIC_UNKNOWN_RULE].upload).assertEqual(10);
      expect(b.byEgress[TRAFFIC_UNKNOWN_EGRESS].download).assertEqual(40);
      expect(b.unattributed.flows).assertEqual(1);
      expect(b.appAttributed.flows).assertEqual(1);
      expect(APP_ATTRIBUTION_UNAVAILABLE_REASON.length > 0).assertTrue();
    });

    it('mergesActiveAndClosed', 0, () => {
      const merged = mergeTrafficGroupMaps(
        { 'DIRECT': { upload: 1, download: 2, flows: 1 } },
        { 'DIRECT': { upload: 10, download: 20, flows: 2 }, 'hk-01': { upload: 5, download: 5, flows: 1 } }
      );
      expect(merged['DIRECT'].upload).assertEqual(11);
      expect(merged['DIRECT'].flows).assertEqual(3);
      expect(merged['hk-01'].download).assertEqual(5);
    });

    it('freezesShortClosedConnection', 0, () => {
      const ledger = new TrafficSessionLedger();
      ledger.observe(100, 200, [flowSampleFromConnection(makeConn('A', ['DIRECT'], 'DomainSuffix', 100, 200))]);
      ledger.observe(100, 200, []);
      expect(ledger.closedByEgress()['DIRECT'].upload).assertEqual(100);
      expect(ledger.closedByEgress()['DIRECT'].flows).assertEqual(1);
      expect(ledger.closedByRule()['DomainSuffix'].flows).assertEqual(1);
      const residual = ledger.residual(100, 200);
      expect(residual.upload).assertEqual(0);
      expect(residual.download).assertEqual(0);
      expect(ledger.seenAppAttribution()).assertFalse();
    });

    it('countsReconnectOnceEach', 0, () => {
      const ledger = new TrafficSessionLedger();
      ledger.observe(50, 60, [flowSampleFromConnection(makeConn('old', ['hk-01'], 'GeoIP', 50, 60))]);
      // 重连：旧 ID 消失冻结，新 ID 累计，Total=120/140。
      ledger.observe(120, 140,
        [flowSampleFromConnection(makeConn('new', ['hk-01'], 'GeoIP', 70, 80, 'com.example.app'))]);
      expect(ledger.closedByEgress()['hk-01'].upload).assertEqual(50);
      expect(ledger.closedByEgress()['hk-01'].flows).assertEqual(1);
      const residual = ledger.residual(120, 140);
      expect(residual.upload).assertEqual(0);
      expect(residual.download).assertEqual(0);
      const session = ledger.sessionTotals(120, 140);
      expect(session.upload).assertEqual(70);
      expect(session.download).assertEqual(80);
      expect(ledger.seenAppAttribution()).assertTrue();
    });

    it('putsUnseenShortConnectionsIntoResidual', 0, () => {
      const ledger = new TrafficSessionLedger();
      // 两次轮询之间开合并关的短连接：从未出现在快照里，但 Total 增长了。
      ledger.observe(0, 0, []);
      ledger.observe(5000, 9000, []);
      const residual = ledger.residual(5000, 9000);
      expect(residual.upload).assertEqual(5000);
      expect(residual.download).assertEqual(9000);
    });

    it('startsNewSessionOnReset', 0, () => {
      const ledger = new TrafficSessionLedger();
      ledger.observe(1000, 2000, [flowSampleFromConnection(makeConn('A', ['DIRECT'], 'Match', 100, 200))]);
      ledger.observe(1000, 2000, []);
      expect(Object.keys(ledger.closedByEgress()).length).assertEqual(1);
      // 全局 Reset：Total 回退 -> 新会话，账本清空，不出现负残差。
      ledger.observe(10, 20, []);
      expect(Object.keys(ledger.closedByEgress()).length).assertEqual(0);
      const residual = ledger.residual(10, 20);
      expect(residual.upload).assertEqual(0);
      expect(residual.download).assertEqual(0);
    });

    it('boundsClosedLedgerWithoutLosingBytes', 0, () => {
      const ledger = new TrafficSessionLedger();
      ledger.observe(0, 0, []);
      const active: FlowSample[] = [];
      for (let i = 0; i < TRAFFIC_MAX_CLOSED_GROUPS + 6; i++) {
        active.push(flowSampleFromConnection(makeConn('id-' + i, ['node-' + i], 'GeoIP', 1, 1)));
      }
      const total: number = TRAFFIC_MAX_CLOSED_GROUPS + 6;
      ledger.observe(total, total, active);
      ledger.observe(total, total, []);
      const closed = ledger.closedByEgress();
      expect(Object.keys(closed).length <= TRAFFIC_MAX_CLOSED_GROUPS + 1).assertTrue();
      let sumUp: number = 0;
      for (const k of Object.keys(closed)) {
        sumUp += closed[k].upload;
      }
      expect(sumUp).assertEqual(total);
    });
  });

  // 会话真相回归：直接驱动生产账本（TrafficSessionService 每 tick 调用的同一函数），
  // 输入为合成 RPC 载荷投影，不读配置、不触网。
  describe('TrafficSession', () => {
    it('buildsStableSessionIdentity', 0, () => {
      expect(trafficSessionIdOf('cfg-01', 1700000000)).assertEqual('cfg-01@1700000000');
      expect(trafficSessionIdOf('', 1700000000)).assertEqual('');
      expect(trafficSessionIdOf('cfg-01', 0)).assertEqual('');
      expect(trafficEpochSecOf(120000, 1700000120000)).assertEqual(1700000000);
      expect(trafficEpochSecOf(0, 1700000120000)).assertEqual(0);
      expect(trafficEpochSecOf(-5, 1700000120000)).assertEqual(0);
      expect(trafficEpochSecOf(9999999999999, 1700000120000)).assertEqual(0);
    });

    it('lateOpenPageAgreesWithEarlyPage', 0, () => {
      // 早页：从会话起点观测；晚页：中途打开，用持久化基线回放同一会话。
      const early = new TrafficSessionLedger();
      early.bindSession('cfg@1700000000', 0, 0, null);
      const late = new TrafficSessionLedger();
      late.bindSession('cfg@1700000000', 5000, 9000, { upload: 0, download: 0 });
      const closed = [flowSampleFromConnection(makeConn('X', ['hk-01'], 'GeoIP', 5000, 9000))];
      // 新消失 ID 暂缓一轮：两轮相同采样后冻结，后打开页回放一致。
      early.observeWithHistory(5000, 9000, [], closed);
      late.observeWithHistory(5000, 9000, [], closed);
      early.observeWithHistory(5000, 9000, [], closed);
      late.observeWithHistory(5000, 9000, [], closed);
      expect(early.sessionTotals(5000, 9000).upload).assertEqual(5000);
      expect(late.sessionTotals(5000, 9000).upload).assertEqual(5000);
      expect(late.sessionTotals(5000, 9000).download).assertEqual(9000);
      expect(late.closedFlowCount()).assertEqual(1);
      expect(late.residual(5000, 9000).upload).assertEqual(0);
    });

    it('reconnectStartsNewSessionWithoutReset', 0, () => {
      const ledger = new TrafficSessionLedger();
      ledger.bindSession('cfg@1000', 0, 0, null);
      ledger.observeWithHistory(5000, 9000,
        [flowSampleFromConnection(makeConn('A', ['DIRECT'], 'Match', 5000, 9000))],
        [flowSampleFromConnection(makeConn('A', ['DIRECT'], 'Match', 5000, 9000))]);
      expect(ledger.sessionTotals(5000, 9000).upload).assertEqual(5000);
      // 重连：纪元变化 -> 新会话，只重定基线，不调全局 Reset，旧字节不再计入。
      const rotated: boolean = ledger.bindSession('cfg@2000', 5000, 9000, null);
      expect(rotated).assertTrue();
      expect(ledger.sessionTotals(5000, 9000).upload).assertEqual(0);
      expect(ledger.closedFlowCount()).assertEqual(0);
      expect(ledger.boundSessionId()).assertEqual('cfg@2000');
      // 同一会话重复绑定不清空。
      expect(ledger.bindSession('cfg@2000', 5000, 9000, null)).assertFalse();
    });

    it('attributesBetweenPollShortFlowFromHistory', 0, () => {
      const ledger = new TrafficSessionLedger();
      ledger.bindSession('cfg@1000', 0, 0, null);
      ledger.observeWithHistory(0, 0, [], []);
      // 短连接：从未出现在任何活跃快照里，只在历史中有最终值；暂缓一轮后冻结。
      ledger.observeWithHistory(5000, 9000, [],
        [flowSampleFromConnection(makeConn('S', ['hk-01'], 'DomainSuffix', 5000, 9000))]);
      expect(ledger.closedFlowCount()).assertEqual(0);
      ledger.observeWithHistory(5000, 9000, [],
        [flowSampleFromConnection(makeConn('S', ['hk-01'], 'DomainSuffix', 5000, 9000))]);
      expect(ledger.closedByEgress()['hk-01'].upload).assertEqual(5000);
      expect(ledger.closedByRule()['DomainSuffix'].flows).assertEqual(1);
      expect(ledger.residual(5000, 9000).upload).assertEqual(0);
      expect(ledger.residual(5000, 9000).download).assertEqual(0);
    });

    it('usesHistoryFinalBytesAfterLastSample', 0, () => {
      const ledger = new TrafficSessionLedger();
      ledger.bindSession('cfg@1000', 0, 0, null);
      const snap = flowSampleFromConnection(makeConn('A', ['DIRECT'], 'Match', 100, 100));
      ledger.observeWithHistory(100, 100, [snap], [snap]);
      // 关闭发生在快照之后：历史最终值 500/700 优先于快照值 100/100；暂缓一轮后冻结。
      const final = flowSampleFromConnection(makeConn('A', ['DIRECT'], 'Match', 500, 700));
      ledger.observeWithHistory(500, 700, [], [final]);
      expect(ledger.closedFlowCount()).assertEqual(0);
      ledger.observeWithHistory(500, 700, [], [final]);
      expect(ledger.closedByEgress()['DIRECT'].upload).assertEqual(500);
      expect(ledger.closedByEgress()['DIRECT'].download).assertEqual(700);
      expect(ledger.residual(500, 700).upload).assertEqual(0);
    });

    it('defersFreezeForJustJoinedFlow', 0, () => {
      const ledger = new TrafficSessionLedger();
      ledger.bindSession('cfg@1000', 0, 0, null);
      // 流在两次 RPC 之间加入：历史有、快照无，暂缓一轮，不提前冻结存活流。
      ledger.observeWithHistory(10, 10, [],
        [flowSampleFromConnection(makeConn('A', ['DIRECT'], 'Match', 10, 10))]);
      expect(ledger.closedFlowCount()).assertEqual(0);
      // 下一轮它出现在活跃集中：暂缓取消，全程零冻结，残差为零。
      const alive = flowSampleFromConnection(makeConn('A', ['DIRECT'], 'Match', 50, 50));
      ledger.observeWithHistory(50, 50, [alive], [alive]);
      expect(ledger.closedFlowCount()).assertEqual(0);
      expect(ledger.sessionTotals(50, 50).upload).assertEqual(50);
      expect(ledger.sessionTotals(50, 50).download).assertEqual(50);
      expect(ledger.residual(50, 50).upload).assertEqual(0);
    });

    it('fallsBackToSnapshotWhenHistoryCleared', 0, () => {
      const ledger = new TrafficSessionLedger();
      ledger.bindSession('cfg@1000', 0, 0, null);
      const a = flowSampleFromConnection(makeConn('A', ['DIRECT'], 'Match', 100, 100));
      ledger.observeWithHistory(100, 100, [a], [a]);
      // 请求记录被清空：活跃消失且历史缺失，暂缓一轮后用最后快照值冻结，总量仍对。
      ledger.observeWithHistory(100, 100, [], []);
      expect(ledger.closedFlowCount()).assertEqual(0);
      ledger.observeWithHistory(100, 100, [], []);
      expect(ledger.closedByEgress()['DIRECT'].upload).assertEqual(100);
      expect(ledger.residual(100, 100).upload).assertEqual(0);
      expect(ledger.residual(100, 100).download).assertEqual(0);
    });

    it('freezesEachIdExactlyOnce', 0, () => {
      const ledger = new TrafficSessionLedger();
      ledger.bindSession('cfg@1000', 0, 0, null);
      const h = [flowSampleFromConnection(makeConn('A', ['DIRECT'], 'Match', 30, 40))];
      ledger.observeWithHistory(30, 40, [], h);
      ledger.observeWithHistory(30, 40, [], h);
      ledger.observeWithHistory(30, 40, [], h);
      expect(ledger.closedFlowCount()).assertEqual(1);
      expect(ledger.closedByEgress()['DIRECT'].upload).assertEqual(30);
    });

    it('tracksAttributionOnlyFromRealMarkers', 0, () => {
      const noAttr = new TrafficSessionLedger();
      noAttr.bindSession('cfg@1000', 0, 0, null);
      noAttr.observeWithHistory(10, 20,
        [flowSampleFromConnection(makeConn('A', [], 'Match', 10, 20))],
        [flowSampleFromConnection(makeConn('A', [], 'Match', 10, 20))]);
      expect(noAttr.seenAppAttribution()).assertFalse();
      const withAttr = new TrafficSessionLedger();
      withAttr.bindSession('cfg@1000', 0, 0, null);
      withAttr.observeWithHistory(10, 20, [],
        [flowSampleFromConnection(makeConn('B', ['DIRECT'], 'Match', 10, 20, 'com.example.app'))]);
      expect(withAttr.seenAppAttribution()).assertTrue();
    });

    it('clampsPersistedBaselineAboveTotals', 0, () => {
      const ledger = new TrafficSessionLedger();
      // 中途发生过全局 Reset：持久化基线高于当前总量，钳制为当前值。
      ledger.bindSession('cfg@1000', 10, 20, { upload: 5000, download: 9000 });
      expect(ledger.sessionTotals(10, 20).upload).assertEqual(0);
      expect(ledger.residual(10, 20).download).assertEqual(0);
    });
  });

  // m01272：会话锚点决议。全部合成输入，驱动生产函数 resolveSessionAnchor +
  // TrafficSessionLedger（与线上同一适配器），不触网、不读配置。
  describe('SessionAnchorResolve', () => {
    const T0: number = ANCHOR_T0;

    it('lateAttachKeepsPreObserveBytes', 0, () => {
      // VPN 早已启动（T0，计数从 0 起）；UI 在总量 5000/9000 时才第一次看到。
      const anchor: SessionAnchor = makeAnchor(T0, 0, 0);
      const nowMs: number = T0 + 60000;
      const res = resolveSessionAnchor({
        tunnelRunning: true, profileId: 'cfg',
        runtimeMs: 60000, nowMs: nowMs,
        anchor: anchor, persisted: null,
        curUp: 5000, curDown: 9000
      });
      expect(res === null).assertFalse();
      if (res) {
        expect(res.anchored).assertTrue();
        expect(res.staleAnchor).assertFalse();
        expect(res.sessionId).assertEqual('cfg@' + T0);
        expect(res.baseUp).assertEqual(0);
        expect(res.baseDown).assertEqual(0);
        // 首页与流量页：两个独立账本实例，同输入必得同一会话累计。
        const home = new TrafficSessionLedger();
        const traffic = new TrafficSessionLedger();
        home.bindSession(res.sessionId, 5000, 9000, { upload: res.baseUp, download: res.baseDown });
        traffic.bindSession(res.sessionId, 5000, 9000, { upload: res.baseUp, download: res.baseDown });
        expect(home.sessionTotals(5000, 9000).upload).assertEqual(5000);
        expect(traffic.sessionTotals(5000, 9000).download).assertEqual(9000);
      }
    });

    it('uiRestartReplaysSameSession', 0, () => {
      // UI 进程重启：新账本实例 + 持久化基线，同一锚点必须回放同一会话。
      // 挂钟跨秒（+90s）也不能翻转身份——这是上一轮 epoch 反推的丢字节 bug。
      const anchor: SessionAnchor = makeAnchor(T0, 0, 0);
      const first = resolveSessionAnchor({
        tunnelRunning: true, profileId: 'cfg',
        runtimeMs: 60000, nowMs: T0 + 60000,
        anchor: anchor, persisted: null,
        curUp: 5000, curDown: 9000
      });
      const second = resolveSessionAnchor({
        tunnelRunning: true, profileId: 'cfg',
        runtimeMs: 150000, nowMs: T0 + 150000,
        anchor: anchor, persisted: { upload: 0, download: 0 },
        curUp: 8000, curDown: 12000
      });
      expect(first === null).assertFalse();
      expect(second === null).assertFalse();
      if (first && second) {
        expect(second.sessionId).assertEqual(first.sessionId);
        expect(second.baseUp).assertEqual(0);
        const restarted = new TrafficSessionLedger();
        restarted.bindSession(second.sessionId, 8000, 12000,
          { upload: second.baseUp, download: second.baseDown });
        // 重启前 5000/9000 + 重启后增量 3000/3000 = 8000/12000，全在同一会话里。
        expect(restarted.sessionTotals(8000, 12000).upload).assertEqual(8000);
        expect(restarted.sessionTotals(8000, 12000).download).assertEqual(12000);
      }
    });

    it('reconnectRotatesSession', 0, () => {
      const anchor2: SessionAnchor = makeAnchor(T0 + 900000, 100, 200);
      const res = resolveSessionAnchor({
        tunnelRunning: true, profileId: 'cfg',
        runtimeMs: 10000, nowMs: T0 + 910000,
        anchor: anchor2, persisted: null,
        curUp: 100, curDown: 200
      });
      expect(res === null).assertFalse();
      if (res) {
        expect(res.anchored).assertTrue();
        expect(res.sessionId).assertEqual('cfg@' + (T0 + 900000));
        const ledger = new TrafficSessionLedger();
        const rotated: boolean = ledger.bindSession(res.sessionId, 100, 200,
          { upload: res.baseUp, download: res.baseDown });
        expect(rotated).assertTrue();
        expect(ledger.sessionTotals(100, 200).upload).assertEqual(0);
      }
    });

    it('staleAnchorFallsBackToEpoch', 0, () => {
      // 隧道换过（只跑了 30s）而锚点还是老的：判过期，回退纪元并标记。
      const old: SessionAnchor = makeAnchor(T0, 0, 0);
      const res = resolveSessionAnchor({
        tunnelRunning: true, profileId: 'cfg',
        runtimeMs: 30000, nowMs: T0 + 900000,
        anchor: old, persisted: null,
        curUp: 400, curDown: 500
      });
      expect(res === null).assertFalse();
      if (res) {
        expect(res.anchored).assertFalse();
        expect(res.staleAnchor).assertTrue();
        expect(res.sessionId).assertEqual(trafficSessionIdOf('cfg', trafficEpochSecOf(30000, T0 + 900000)));
      }
    });

    it('missingAnchorKeepsLegacy', 0, () => {
      const res = resolveSessionAnchor({
        tunnelRunning: true, profileId: 'cfg',
        runtimeMs: 60000, nowMs: T0 + 60000,
        anchor: null, persisted: null,
        curUp: 5000, curDown: 9000
      });
      expect(res === null).assertFalse();
      if (res) {
        expect(res.anchored).assertFalse();
        expect(res.baseUp).assertEqual(5000);
        const withBase = resolveSessionAnchor({
          tunnelRunning: true, profileId: 'cfg',
          runtimeMs: 60000, nowMs: T0 + 60000,
          anchor: null, persisted: { upload: 100, download: 200 },
          curUp: 5000, curDown: 9000
        });
        expect(withBase === null).assertFalse();
        if (withBase) {
          expect(withBase.baseUp).assertEqual(100);
          expect(withBase.baseDown).assertEqual(200);
        }
      }
    });

    it('missingRuntimeTrustsAnchorOrDisconnects', 0, () => {
      const anchor: SessionAnchor = makeAnchor(T0, 0, 0);
      const trusted = resolveSessionAnchor({
        tunnelRunning: true, profileId: 'cfg',
        runtimeMs: null, nowMs: T0 + 60000,
        anchor: anchor, persisted: null,
        curUp: 5000, curDown: 9000
      });
      expect(trusted === null).assertFalse();
      if (trusted) {
        expect(trusted.anchored).assertTrue();
      }
      const unknown = resolveSessionAnchor({
        tunnelRunning: true, profileId: 'cfg',
        runtimeMs: null, nowMs: T0 + 60000,
        anchor: null, persisted: null,
        curUp: 5000, curDown: 9000
      });
      expect(unknown === null).assertTrue();
    });

    it('clampsAnchorStartAboveTotals', 0, () => {
      // 隧道内发生过 Reset：锚点启动字节高于当前总量，钳制，不出现负累计。
      const anchor: SessionAnchor = makeAnchor(T0, 8000, 9000);
      const res = resolveSessionAnchor({
        tunnelRunning: true, profileId: 'cfg',
        runtimeMs: 60000, nowMs: T0 + 60000,
        anchor: anchor, persisted: null,
        curUp: 5000, curDown: 9000
      });
      expect(res === null).assertFalse();
      if (res) {
        expect(res.baseUp).assertEqual(5000);
        expect(res.baseDown).assertEqual(9000);
      }
    });

    it('rejectsBadTunnelState', 0, () => {
      const anchor: SessionAnchor = makeAnchor(T0, 0, 0);
      expect(resolveSessionAnchor({
        tunnelRunning: false, profileId: 'cfg',
        runtimeMs: 60000, nowMs: T0 + 60000,
        anchor: anchor, persisted: null,
        curUp: 1, curDown: 1
      }) === null).assertTrue();
      expect(resolveSessionAnchor({
        tunnelRunning: true, profileId: '',
        runtimeMs: 60000, nowMs: T0 + 60000,
        anchor: anchor, persisted: null,
        curUp: 1, curDown: 1
      }) === null).assertTrue();
      // 版本不对 / 配置不对的锚点：回退 legacy，不认锚点身份。
      const badVersion: SessionAnchor = makeAnchor(T0, 0, 0);
      badVersion.v = 999;
      const fellBack = resolveSessionAnchor({
        tunnelRunning: true, profileId: 'cfg',
        runtimeMs: 60000, nowMs: T0 + 60000,
        anchor: badVersion, persisted: null,
        curUp: 1, curDown: 1
      });
      expect(fellBack === null).assertFalse();
      if (fellBack) {
        expect(fellBack.anchored).assertFalse();
      }
      const wrongProfile: SessionAnchor = makeAnchor(T0, 0, 0);
      wrongProfile.profileId = 'other';
      const fellBack2 = resolveSessionAnchor({
        tunnelRunning: true, profileId: 'cfg',
        runtimeMs: 60000, nowMs: T0 + 60000,
        anchor: wrongProfile, persisted: null,
        curUp: 1, curDown: 1
      });
      expect(fellBack2 === null).assertFalse();
      if (fellBack2) {
        expect(fellBack2.anchored).assertFalse();
      }
    });

    it('shortFlowWithAnchorBaseline', 0, () => {
      // 生产适配器联调：锚点决议 + 真账本 + 轮询间隙短连接，同一会话累计精确。
      const anchor: SessionAnchor = makeAnchor(T0, 0, 0);
      const res = resolveSessionAnchor({
        tunnelRunning: true, profileId: 'cfg',
        runtimeMs: 1000, nowMs: T0 + 1000,
        anchor: anchor, persisted: null,
        curUp: 0, curDown: 0
      });
      expect(res === null).assertFalse();
      if (res) {
        const ledger = new TrafficSessionLedger();
        ledger.bindSession(res.sessionId, 0, 0,
          { upload: res.baseUp, download: res.baseDown });
        ledger.observeWithHistory(0, 0, [], []);
        ledger.observeWithHistory(500, 700, [],
          [flowSampleFromConnection(makeConn('S', ['hk-01'], 'DomainSuffix', 500, 700))]);
        ledger.observeWithHistory(500, 700, [],
          [flowSampleFromConnection(makeConn('S', ['hk-01'], 'DomainSuffix', 500, 700))]);
        expect(ledger.closedFlowCount()).assertEqual(1);
        expect(ledger.sessionTotals(500, 700).upload).assertEqual(500);
        expect(ledger.closedByRule()['DomainSuffix'].download).assertEqual(700);
        expect(ledger.residual(500, 700).upload).assertEqual(0);
      }
    });
  });
}
