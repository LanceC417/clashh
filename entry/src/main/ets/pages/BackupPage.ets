// 备份导出与恢复分开呈现：新备份设置密码；恢复先选文件、再解密预览和确认。
import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { I18n } from 'proxy_core';
import { immersiveDestinationTitle } from '../common/ImmersiveDestinationTitle';
import { showClashToast, showClashDialog } from '../common/ClashPopup';
import { BackupService, BackupDocument } from '../service/BackupService';
import { refreshAllCards } from '../service/CardStateStore';

@Component
export struct BackupPage {
  @State private password: string = '';
  @State private confirmation: string = '';
  @State private busy: boolean = false;
  @State private flow: 'choose' | 'export' | 'restore' = 'choose';
  @State private restoreFileSelected: boolean = false;
  @State private preview: BackupDocument | null = null;
  @State private status: string = '';
  private encryptedBackup: Uint8Array | null = null;
  private titleOptions: NavigationTitleOptions = immersiveDestinationTitle();

  private service(): BackupService {
    return new BackupService(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  private message(key: string): string { return I18n.t(key); }

  private fail(error: Error): void {
    const known = ['backup_password_rule', 'backup_auth_failed', 'backup_invalid', 'backup_unsupported',
      'backup_too_large', 'backup_requires_offline', 'backup_busy', 'backup_settings_rollback_failed'];
    this.status = I18n.t(known.includes(error.message) ? error.message : 'backup_operation_failed');
  }

  private clearSelectedFile(): void {
    this.encryptedBackup?.fill(0);
    this.encryptedBackup = null;
    this.restoreFileSelected = false;
  }

  private resetFlow(): void {
    if (this.busy) return;
    this.clearSelectedFile();
    this.preview = null;
    this.password = '';
    this.confirmation = '';
    this.status = '';
    this.flow = 'choose';
  }

  private beginExport(): void {
    if (this.busy) return;
    this.resetFlow();
    this.flow = 'export';
  }

  private async exportBackup(): Promise<void> {
    if (this.busy || this.flow !== 'export') return;
    if (this.password !== this.confirmation) { this.status = I18n.t('backup_password_mismatch'); return; }
    this.busy = true;
    this.status = '';
    try {
      const encrypted = await this.service().exportBytes(this.password);
      try {
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        const options = new picker.DocumentSaveOptions();
        options.newFileNames = ['ClashH-backup.chbk'];
        options.fileSuffixChoices = ['ClashH|.chbk'];
        const result = await new picker.DocumentViewPicker(context).save(options);
        if (result.length > 0) {
          await this.service().writeFile(result[0], encrypted);
          this.status = I18n.t('backup_export_success');
        }
      } finally { encrypted.fill(0); }
    } catch (error) { this.fail(error as Error); }
    finally { this.password = ''; this.confirmation = ''; this.busy = false; }
  }

  private async selectBackup(): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    this.status = '';
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      const result = await new picker.DocumentViewPicker(context).select(options);
      if (result.length === 0) return;
      const bytes = await this.service().readFile(result[0]);
      this.clearSelectedFile();
      this.encryptedBackup = bytes;
      this.restoreFileSelected = true;
      this.preview = null;
      this.password = '';
      this.confirmation = '';
      this.flow = 'restore';
    } catch (error) { this.fail(error as Error); }
    finally { this.busy = false; }
  }

  private async importBackup(): Promise<void> {
    if (this.busy || this.flow !== 'restore' || this.encryptedBackup === null) return;
    this.busy = true;
    this.preview = null;
    this.status = '';
    try {
      this.preview = await this.service().importBytes(this.encryptedBackup, this.password);
      this.clearSelectedFile();
    } catch (error) { this.fail(error as Error); }
    finally { this.password = ''; this.confirmation = ''; this.busy = false; }
  }

  private async restore(replace: boolean): Promise<void> {
    if (this.busy || this.flow !== 'restore' || this.preview === null) return;
    const document: BackupDocument = this.preview;
    this.busy = true;
    try {
      const result = await showClashDialog(this.getUIContext(), {
        title: I18n.t(replace ? 'backup_replace' : 'backup_merge'),
        message: I18n.t(replace ? 'backup_replace_warning' : 'backup_merge_warning'),
        buttons: [
          { text: I18n.t('common_cancel'), color: $r('sys.color.font_secondary') },
          { text: I18n.t('backup_confirm'), color: $r('app.color.brand') }
        ]
      });
      if (result.index !== 1) return;
      await this.service().restore(document, replace);
      this.preview = null;
      this.flow = 'choose';
      this.status = I18n.t('backup_restore_success');
      const changeEpoch = AppStorage.get<number>('ClashH.profileChangeEpoch') ?? 0;
      AppStorage.setOrCreate<number>('ClashH.profileChangeEpoch', changeEpoch + 1);
      void refreshAllCards(this.getUIContext().getHostContext() as common.UIAbilityContext, false);
      showClashToast(this.getUIContext(), this.status);
    } catch (error) {
      const err = error as Error;
      if (err.message === 'dialog_cancelled') return;
      this.fail(err);
    }
    finally { this.busy = false; }
  }

  aboutToDisappear(): void {
    this.password = '';
    this.confirmation = '';
    this.clearSelectedFile();
    this.preview = null;
  }

  private handleBack(): boolean {
    // 文件选择器与密码学操作尚在运行时，不允许切换操作把两条流程交错起来。
    if (this.busy) return true;
    if (this.flow === 'choose') return false;
    this.resetFlow();
    return true;
  }

  @Builder
  private chooseActions() {
    Column({ space: 12 }) {
      Text($r('app.string.backup_export')).fontSize(18).fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary')).width('100%')
      Text($r('app.string.backup_export_description')).fontSize(14)
        .fontColor($r('sys.color.font_secondary')).width('100%')
      Button($r('app.string.backup_export')).width('100%').enabled(!this.busy)
        .onClick(() => { this.beginExport(); })
    }.width('100%').padding(18).borderRadius(16)
      .backgroundColor($r('sys.color.comp_background_primary'))
    Column({ space: 12 }) {
      Text($r('app.string.backup_restore_section')).fontSize(18).fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary')).width('100%')
      Text($r('app.string.backup_restore_description')).fontSize(14)
        .fontColor($r('sys.color.font_secondary')).width('100%')
      Button($r('app.string.backup_select_file')).width('100%').enabled(!this.busy)
        .onClick(() => { this.selectBackup(); })
    }.width('100%').padding(18).borderRadius(16)
      .backgroundColor($r('sys.color.comp_background_primary'))
  }

  @Builder
  private exportForm() {
    Text($r('app.string.backup_export_password_hint')).fontSize(14)
      .fontColor($r('sys.color.font_secondary')).width('100%')
    TextInput({ text: this.password, placeholder: this.message('backup_password') })
      .type(InputType.Password).maxLength(128)
      .accessibilityText($r('app.string.backup_password')).enabled(!this.busy)
      .onChange((value: string) => { this.password = value; })
    TextInput({ text: this.confirmation, placeholder: this.message('backup_confirm_password') })
      .type(InputType.Password).maxLength(128)
      .accessibilityText($r('app.string.backup_confirm_password')).enabled(!this.busy)
      .onChange((value: string) => { this.confirmation = value; })
    Button($r('app.string.backup_export')).width('100%').enabled(!this.busy)
      .onClick(() => { this.exportBackup(); })
  }

  @Builder
  private restoreForm() {
    if (this.preview === null) {
      Text($r('app.string.backup_file_selected')).fontSize(15)
        .fontColor($r('sys.color.font_primary')).width('100%')
      Text($r('app.string.backup_restore_password_hint')).fontSize(14)
        .fontColor($r('sys.color.font_secondary')).width('100%')
      TextInput({ text: this.password, placeholder: this.message('backup_original_password') })
        .type(InputType.Password).maxLength(128)
        .accessibilityText($r('app.string.backup_original_password')).enabled(!this.busy)
        .onChange((value: string) => { this.password = value; })
      Button($r('app.string.backup_decrypt')).width('100%')
        .enabled(!this.busy && this.restoreFileSelected)
        .onClick(() => { this.importBackup(); })
      Button($r('app.string.backup_choose_other_file'), { buttonStyle: ButtonStyleMode.TEXTUAL })
        .enabled(!this.busy).onClick(() => { this.selectBackup(); })
    } else {
      Text($r('app.string.backup_preview_title')).fontSize(18).fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary')).width('100%')
      Text(I18n.t('backup_preview', this.preview.profiles.entries.length,
        new Date(this.preview.createdAt).toLocaleString()))
        .fontSize(14).fontColor($r('sys.color.font_primary')).width('100%')
      Text($r('app.string.backup_preview_hint')).fontSize(14)
        .fontColor($r('sys.color.font_secondary')).width('100%')
      Button($r('app.string.backup_merge')).width('100%').enabled(!this.busy)
        .onClick(() => { this.restore(false); })
      Button($r('app.string.backup_replace'), { buttonStyle: ButtonStyleMode.TEXTUAL })
        .width('100%').enabled(!this.busy).fontColor($r('app.color.error'))
        .onClick(() => { this.restore(true); })
    }
  }

  build() {
    NavDestination() {
      Scroll() {
        Column({ space: 16 }) {
          Text($r('app.string.backup_warning')).fontSize(14).fontColor($r('sys.color.font_secondary'))
            .width('100%')
          if (this.flow === 'choose') {
            this.chooseActions()
          } else if (this.flow === 'export') {
            this.exportForm()
          } else {
            this.restoreForm()
          }
          if (this.busy) { LoadingProgress().width(32).height(32) }
          if (this.status.length > 0) {
            Text(this.status).fontSize(14).fontColor($r('sys.color.font_secondary')).width('100%')
          }
          if (this.flow !== 'choose') {
            Button($r('app.string.backup_back_to_actions'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .enabled(!this.busy).onClick(() => { this.resetFlow(); })
          }
        }.width('100%').padding(20)
      }.width('100%').height('100%').scrollBar(BarState.Auto)
    }
    .title(this.flow === 'export' ? $r('app.string.backup_export') :
      this.flow === 'restore' ? $r('app.string.backup_restore_section') : $r('app.string.backup_title'), this.titleOptions)
    .onBackPressed(() => this.handleBack())
    .hideBackButton(false).width('100%').height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
  }
}
