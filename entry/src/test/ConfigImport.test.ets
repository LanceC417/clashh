// ConfigImport：配置导入安全相关纯逻辑的合成测试（不触碰真实文件、网络、订阅或签名材料）。
// 覆盖：分享链接逐条错误、订阅 HTTPS 策略与名称脱敏、YAML 真实结构校验、
// Content-Length/流式大小判定、索引损坏时的备份/重建计划。

import { describe, expect, it } from '@ohos/hypium';
import {
  checkDownloadSize,
  inspectConfigContent,
  inspectIndexContent,
  inspectSubscriptionUrl,
  parseContentLength,
  planIndexRecovery,
  recoverProfileFiles,
  shouldRestoreCurrentProfile
} from '../main/ets/service/ProfileInput';
import { convertShareLinks, ShareLinkConvertError } from '../main/ets/service/ShareLinkParser';

const VALID_VLESS = 'vless://11111111-2222-3333-4444-555555555555@hk1.example.com:443' +
  '?encryption=none&security=tls&type=tcp#香港 01';
const VALID_TROJAN = 'trojan://secret@us1.example.com:443?type=tcp#美国 01';

function convertErrorOf(raw: string): ShareLinkConvertError | undefined {
  try {
    convertShareLinks(raw);
    return undefined;
  } catch (error) {
    return error instanceof ShareLinkConvertError ? error : undefined;
  }
}

export default function configImportTest(): void {
  describe('ActivationRollback', () => {
    it('restoresPreviousProfileOnlyWhenSwitching', 0, () => {
      // 切换失败：索引必须回到旧配置，内核也按旧配置恢复。
      expect(shouldRestoreCurrentProfile('old-uid', 'new-uid')).assertTrue();
    });
    it('doesNotRollBackOnFirstActivation', 0, () => {
      // 首次启用失败：没有旧配置可回滚，新配置本体仍保留在列表中。
      expect(shouldRestoreCurrentProfile('', 'new-uid')).assertFalse();
    });
    it('doesNotRollBackWhenSameProfileRetried', 0, () => {
      expect(shouldRestoreCurrentProfile('same-uid', 'same-uid')).assertFalse();
    });
  });

  describe('ShareLinkErrors', () => {
    it('collectsPerLineReasonsAndRejectsWholeInput', 0, () => {
      // 第 1 条有效，后面每条都有不同问题；整体必须失败，不能产出只含第 1 条的半份 YAML。
      const raw = [
        VALID_VLESS,
        'vmess://not-base64!!',
        'vless://@missing-host.example.com:443#缺 uuid',
        'trojan://secret@port.example.com:99999#坏端口',
        'hysteria3://user@example.com:443#不支持的协议'
      ].join('\n');
      const error = convertErrorOf(raw);
      expect(error !== undefined).assertTrue();
      if (error === undefined) {
        return;
      }
      expect(error.errors.length).assertEqual(4);
      expect(error.errors[0].line).assertEqual(2);
      expect(error.errors[0].scheme).assertEqual('vmess');
      expect(error.errors[1].line).assertEqual(3);
      expect(error.errors[1].reason.indexOf('uuid') >= 0).assertTrue();
      expect(error.errors[2].line).assertEqual(4);
      expect(error.errors[2].reason.indexOf('端口') >= 0).assertTrue();
      expect(error.errors[3].line).assertEqual(5);
      expect(error.errors[3].reason.indexOf('不支持') >= 0).assertTrue();
      expect(error.message.indexOf('第 2 条') >= 0).assertTrue();
    });

    it('reportsMissingHost', 0, () => {
      const error = convertErrorOf('trojan://secret@:443#缺主机');
      expect(error !== undefined).assertTrue();
      if (error === undefined) {
        return;
      }
      expect(error.errors.length).assertEqual(1);
      expect(error.errors[0].reason.indexOf('主机') >= 0).assertTrue();
    });

    it('reportsMissingPort', 0, () => {
      const error = convertErrorOf('trojan://secret@no-port.example.com#缺端口');
      expect(error !== undefined).assertTrue();
      if (error === undefined) {
        return;
      }
      expect(error.errors[0].reason.indexOf('缺少端口') >= 0).assertTrue();
    });

    it('reportsNonNumericPort', 0, () => {
      const error = convertErrorOf('trojan://secret@host.example.com:abc#坏端口');
      expect(error !== undefined).assertTrue();
      if (error === undefined) {
        return;
      }
      expect(error.errors[0].reason.indexOf('端口无效') >= 0).assertTrue();
    });

    it('reportsUnsupportedScheme', 0, () => {
      const error = convertErrorOf('socks5://user:pass@host.example.com:1080#不支持');
      expect(error !== undefined).assertTrue();
      if (error === undefined) {
        return;
      }
      expect(error.errors[0].reason.indexOf('不支持') >= 0).assertTrue();
    });

    it('reportsMissingLineScheme', 0, () => {
      const error = convertErrorOf(VALID_VLESS + '\n只是一段普通文本');
      expect(error !== undefined).assertTrue();
      if (error === undefined) {
        return;
      }
      expect(error.errors.length).assertEqual(1);
      expect(error.errors[0].line).assertEqual(2);
      expect(error.errors[0].reason.indexOf('://') >= 0).assertTrue();
    });

    it('keepsCredentialsOutOfErrorText', 0, () => {
      const error = convertErrorOf('trojan://secret-password@host.example.com:99999#x');
      expect(error !== undefined).assertTrue();
      if (error === undefined) {
        return;
      }
      expect(error.message.indexOf('secret-password')).assertEqual(-1);
      expect(error.errors[0].reason.indexOf('secret-password')).assertEqual(-1);
    });

    it('acceptsAllValidLinks', 0, () => {
      const result = convertShareLinks(VALID_VLESS + '\n' + VALID_TROJAN);
      expect(result.count).assertEqual(2);
      expect(result.yaml.indexOf('proxies:') >= 0).assertTrue();
    });
  });

  describe('SubscriptionUrlPolicy', () => {
    it('rejectsPlainHttpByDefault', 0, () => {
      const info = inspectSubscriptionUrl('http://sub.example.com/a?token=secret');
      expect(info.valid).assertFalse();
      expect(info.secure).assertFalse();
      expect(info.reason.indexOf('http') >= 0).assertTrue();
      expect(info.host).assertEqual('sub.example.com');
    });

    it('allowsHttpOnlyAfterExplicitConfirmation', 0, () => {
      const info = inspectSubscriptionUrl('http://sub.example.com/a?token=secret', true);
      expect(info.valid).assertTrue();
      expect(info.secure).assertFalse();
    });

    it('defaultsToHttps', 0, () => {
      const info = inspectSubscriptionUrl('https://sub.example.com/sub');
      expect(info.valid).assertTrue();
      expect(info.secure).assertTrue();
      expect(info.host).assertEqual('sub.example.com');
    });

    it('stripsCredentialsPortAndPathFromHost', 0, () => {
      const info = inspectSubscriptionUrl('https://user:pass@Sub.Example.com:8443/sub/path?token=abc#frag');
      expect(info.host).assertEqual('sub.example.com');
      expect(info.host.indexOf('user') < 0).assertTrue();
      expect(info.host.indexOf('token') < 0).assertTrue();
      expect(info.host.indexOf('/') < 0).assertTrue();
    });

    it('rejectsNonHttpSchemeAndMissingHost', 0, () => {
      expect(inspectSubscriptionUrl('ftp://example.com/sub').valid).assertFalse();
      const noHost = inspectSubscriptionUrl('https:///only-path');
      expect(noHost.valid).assertFalse();
      expect(noHost.reason.indexOf('主机') >= 0).assertTrue();
    });
  });

  describe('ConfigContentValidation', () => {
    it('rejectsEmptyShellWithCommentedKeywords', 0, () => {
      const content = '# proxies:\n#   - name: fake\n# proxy-groups:\n# proxy-providers:\nrules:\n  - MATCH,DIRECT';
      const check = inspectConfigContent(content);
      expect(check.valid).assertFalse();
      expect(check.proxyCount).assertEqual(0);
      expect(check.reason.indexOf('proxies') >= 0).assertTrue();
    });

    it('rejectsEmptyProxiesAndGroupsOnly', 0, () => {
      expect(inspectConfigContent('proxies: []\nproxy-groups: []').valid).assertFalse();
      const groupsOnly = 'proxy-groups:\n  - name: G\n    type: select\n    proxies: [a]';
      expect(inspectConfigContent(groupsOnly).valid).assertFalse();
    });

    it('acceptsRealProxiesList', 0, () => {
      const content = 'mixed-port: 7890\nproxies:\n  - name: ss-1\n    type: ss\n' +
        '    server: 192.0.2.10\n    port: 443\n    cipher: aes-128-gcm\n    password: synthetic';
      const check = inspectConfigContent(content);
      expect(check.valid).assertTrue();
      expect(check.proxyCount).assertEqual(1);
    });

    it('acceptsProxyProvidersOnly', 0, () => {
      const content = 'proxy-providers:\n  synthetic-airport:\n    type: http\n' +
        '    url: "https://provider.example.com/sub"\n    path: ./provider.yaml';
      const check = inspectConfigContent(content);
      expect(check.valid).assertTrue();
      expect(check.providerCount).assertEqual(1);
    });

    it('rejectsTopLevelSequenceAndBrokenYaml', 0, () => {
      expect(inspectConfigContent('- proxies\n- proxy-groups').valid).assertFalse();
      expect(inspectConfigContent('proxies: [unclosed').valid).assertFalse();
      expect(inspectConfigContent('').valid).assertFalse();
    });

    it('isNotFooledByKeywordInsideRuleString', 0, () => {
      // 旧实现按字符串包含判断会把这个当成有效配置。
      const content = 'rules:\n  - DOMAIN,proxies:fake.example.com,DIRECT';
      expect(inspectConfigContent(content).valid).assertFalse();
    });
  });

  describe('DownloadSizeLimits', () => {
    it('parsesContentLengthCaseInsensitively', 0, () => {
      // 显式标注 Record 再传入，避免 ArkTS 对“无类型对象字面量”的限制。
      const lowercase: Record<string, string | number> = { 'content-length': '1048576' };
      const capitalized: Record<string, string> = { 'Content-Length': '12' };
      const numeric: Record<string, string | number> = { 'content-length': 2048 };
      expect(parseContentLength(lowercase)).assertEqual(1048576);
      expect(parseContentLength(capitalized)).assertEqual(12);
      expect(parseContentLength(numeric)).assertEqual(2048);
    });

    it('ignoresInvalidContentLength', 0, () => {
      const empty: Record<string, string> = {};
      const invalid: Record<string, string> = { 'content-length': 'abc' };
      const negative: Record<string, string> = { 'content-length': '-5' };
      expect(parseContentLength(undefined)).assertEqual(-1);
      expect(parseContentLength(empty)).assertEqual(-1);
      expect(parseContentLength(invalid)).assertEqual(-1);
      expect(parseContentLength(negative)).assertEqual(-1);
    });

    it('flagsDeclaredAndStreamedOversize', 0, () => {
      const max = 10 * 1024 * 1024;
      expect(checkDownloadSize(max + 1, 0, max).exceeded).assertTrue();
      expect(checkDownloadSize(1024, max + 1, max).exceeded).assertTrue();
      expect(checkDownloadSize(1024, 2048, max).exceeded).assertFalse();
      expect(checkDownloadSize(-1, 2048, max).reason.length).assertEqual(0);
      expect(checkDownloadSize(0, 0, max).reason.length).assertEqual(0);
    });
  });

  describe('IndexRecovery', () => {
    const validIndex = '{"profiles":[{"uid":"100-1","name":"配置 A","type":"local"}],"current":"100-1"}';

    it('acceptsValidIndexAndRejectsCorruption', 0, () => {
      const valid = inspectIndexContent(validIndex);
      expect(valid.valid).assertTrue();
      expect(valid.profileCount).assertEqual(1);
      expect(inspectIndexContent(undefined).valid).assertFalse();
      expect(inspectIndexContent('not-json').valid).assertFalse();
      expect(inspectIndexContent('{"profiles":[{"name":"缺 uid"}],"current":""}').valid).assertFalse();
      expect(inspectIndexContent('{"profiles":"not-array","current":""}').valid).assertFalse();
    });

    it('usesValidIndexDirectly', 0, () => {
      const plan = planIndexRecovery(validIndex, undefined, ['100-1.yaml']);
      expect(plan.action).assertEqual('use-index');
      expect(plan.reason.length).assertEqual(0);
    });

    it('restoresFromBackupWhenIndexCorrupted', 0, () => {
      const plan = planIndexRecovery('{"profiles":[', validIndex, ['100-1.yaml']);
      expect(plan.action).assertEqual('restore-backup');
      expect(plan.reason.indexOf('备份') >= 0).assertTrue();
    });

    it('restoresFromBackupWhenIndexMissing', 0, () => {
      const plan = planIndexRecovery(undefined, validIndex, []);
      expect(plan.action).assertEqual('restore-backup');
    });

    it('rebuildsMinimalIndexFromYamlFiles', 0, () => {
      const plan = planIndexRecovery('{bad json', undefined,
        ['200-2.yaml', '100-1.yaml', 'index.json.bak', 'notes.txt', '../escape.yaml']);
      expect(plan.action).assertEqual('rebuild');
      expect(plan.profiles.length).assertEqual(2);
      expect(plan.profiles[0].uid).assertEqual('100-1');
      expect(plan.profiles[0].file).assertEqual('100-1.yaml');
      expect(plan.profiles[1].uid).assertEqual('200-2');
    });

    it('returnsEmptyWithoutDeletingWhenNothingRecoverable', 0, () => {
      const plan = planIndexRecovery('{bad json', '{also bad', ['notes.txt']);
      expect(plan.action).assertEqual('empty');
      expect(plan.reason.indexOf('损坏') >= 0).assertTrue();
      const fresh = planIndexRecovery(undefined, undefined, []);
      expect(fresh.action).assertEqual('empty');
      expect(fresh.reason).assertEqual('尚未导入配置');
    });

    it('recoversOnlySafeYamlFileNames', 0, () => {
      const recovered = recoverProfileFiles([
        '../../evil.yaml', '../evil.yaml', 'a.yml', 'a.yaml', 'a.yaml', 'tmp.yaml.tmp',
        '/abs/path.yaml', 'b-2_ok.yaml'
      ]);
      expect(recovered.length).assertEqual(2);
      expect(recovered[0].uid).assertEqual('a');
      expect(recovered[1].uid).assertEqual('b-2_ok');
    });
  });
}
