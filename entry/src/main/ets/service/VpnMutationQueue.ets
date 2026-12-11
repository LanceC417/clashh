// VPN 扩展内的操作事务。RPC 的编解码仍可并发，但共享一个内核的写操作不能交叉。
export class VpnMutationQueue {
  private tail: Promise<void> = Promise.resolve();

  run(operation: () => Promise<string>): Promise<string> {
    const result: Promise<string> = this.tail.then(operation);
    // 只有调用者收到失败；后续操作仍能运行。
    this.tail = result.then((): void => {}, (): void => {});
    return result;
  }
}
