import { PrivacyPolicyView } from '../components/PrivacyPolicyView';

@Entry
@Component
struct PrivacyConsent {
  build() {
    Stack() {
      PrivacyPolicyView({ consent: true })
    }.width('100%').height('100%').backgroundColor($r('app.color.privacy_bg'))
  }
}
