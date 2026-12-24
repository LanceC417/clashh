import { PrivacyPolicyView } from '../components/PrivacyPolicyView';

@Entry
@Component
struct PrivacyPolicy {
  build() {
    Stack() {
      PrivacyPolicyView({ consent: false })
    }.width('100%').height('100%').backgroundColor($r('app.color.privacy_bg'))
  }
}
