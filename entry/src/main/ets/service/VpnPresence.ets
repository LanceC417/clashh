/** 只把可用证据用于连接状态判断；一次采样失败不等于断流。 */
export class VpnPresence {
  private active: boolean = false;
  private lossSamples: number = 0;
  private unknownSamples: number = 0;

  isChecking(): boolean {
    return this.unknownSamples >= 2;
  }

  update(system: boolean | null, core: boolean | null): boolean {
    this.unknownSamples = system === null && core === null ? this.unknownSamples + 1 : 0;
    if ((system === true && core !== false) || (system === null && core === true)) {
      this.lossSamples = 0;
      this.active = true;
    } else if (system === false && core === false) {
      this.lossSamples = 0;
      this.active = false;
    } else if (system === false || core === false) {
      this.lossSamples++;
      if (this.lossSamples >= 2) {
        this.active = false;
      }
    } else {
      // 两个来源均暂不可用，未取得新的正面或负面证据。
      this.lossSamples = 0;
    }
    return this.active;
  }
}
