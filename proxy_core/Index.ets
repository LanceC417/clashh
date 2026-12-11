// proxy_core 模块对外导出
export { ClashClient, ClashClientState } from './src/main/ets/core/ClashClient';
export { RpcMethod, RpcRequest, RpcResult } from './src/main/ets/core/RpcProtocol';
export {
  encodeFrame, RpcFrameDecoder, RpcFrameError, RpcFrameErrorCode, RpcFrameBatch,
  RPC_FRAME_DELIMITER, RPC_MAX_FRAME_BYTES, RPC_MAX_BUFFER_BYTES
} from './src/main/ets/core/RpcFraming';
export { SocketProxyService } from './src/main/ets/core/SocketProxyService';
export { ClashVpnService, DEFAULT_TUN_IP, DEFAULT_DNS, DEFAULT_MTU } from './src/main/ets/core/ClashVpnService';

// 数据模型
export { Proxy, ProxyType, ProxyGroup, DelayHistory, isProxyGroup } from './src/main/ets/models/Proxy';
export { ConnectionInfo, ConnectionMetaData } from './src/main/ets/models/Connection';
export { Profile, ProfileType, SubscriptionInfo } from './src/main/ets/models/Profile';
export { ClashConfig, TunConfig, DnsConfig, ProxyMode, TunStack } from './src/main/ets/models/ClashConfig';
export { TrafficInfo, LogInfo, LogLevel, IpInfo } from './src/main/ets/models/Common';
export {
  TRAFFIC_UNKNOWN_EGRESS, TRAFFIC_UNKNOWN_RULE, TRAFFIC_OVERFLOW_GROUP,
  TRAFFIC_MAX_CLOSED_GROUPS, TRAFFIC_MAX_FROZEN_IDS, APP_ATTRIBUTION_UNAVAILABLE_REASON,
  FlowSample, TrafficGroupBytes, TrafficBreakdown,
  FrozenFlowContribution, SessionByteBaseline, omitRecordKey, copyTrafficGroupMap,
  trafficEgressOf, trafficRuleOf, aggregateTrafficFlows, mergeTrafficGroupMaps,
  flowSampleFromConnection, TrafficSessionLedger,
  trafficSessionIdOf, trafficEpochSecOf,
  SESSION_ANCHOR_VERSION, SESSION_ANCHOR_MAX_DRIFT_MS,
  SessionAnchor, SessionResolveInput, SessionResolution,
  resolveSessionAnchor
} from './src/main/ets/models/Common';
export { AppState } from './src/main/ets/state/AppState';
