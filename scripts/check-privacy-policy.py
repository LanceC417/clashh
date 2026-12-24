#!/usr/bin/env python3
# Verify the application's complete offline policy against the website source.
from pathlib import Path
from html.parser import HTMLParser
import json
ROOT = Path(__file__).resolve().parents[1]
RES = ROOT / 'entry/src/main/resources'
class Parser(HTMLParser):
    def __init__(self):
        super().__init__(); self.zone=None; self.inmain=False; self.blocks={'zh':[], 'en':[]}; self.current=None; self.tag=None
    def handle_starttag(self, tag, attrs):
        d=dict(attrs)
        if tag=='main': self.inmain=True; self.zone='zh'
        if not self.inmain: return
        if tag=='article': self.zone=d.get('id','zh')
        if tag in ('p','h2','li') and self.current is None: self.current=[]; self.tag=tag
        if tag=='br' and self.current is not None: self.current.append('\n')
    def handle_endtag(self, tag):
        if self.current is not None and self.tag==tag:
            v=''.join(self.current).strip()
            if v and v!='PRIVACY POLICY' and self.zone in self.blocks: self.blocks[self.zone].append(v)
            self.current=None; self.tag=None
        if tag=='main': self.inmain=False
    def handle_data(self, data):
        if self.current is not None: self.current.append(data)
p=Parser();p.feed((ROOT/'website/public/privacy.html').read_text())
for locale, lang in [('base','zh'),('zh_CN','zh'),('zh','zh'),('en_US','en')]:
    path=RES/locale/'element/string.json'
    if not path.exists():
        assert locale not in ('base','en_US'), locale
        continue
    body=next(v['value'] for v in json.loads(path.read_text())['string'] if v['name']=='privacy_policy_body')
    assert len(p.blocks[lang])>5, (locale,'missing policy')
    assert body=='\n\n'.join(p.blocks[lang]), (locale, 'policy drift: sync complete text before release')
routes=json.loads((RES/'base/profile/main_pages.json').read_text())['src']
assert len(routes)==len(set(routes)) and 'pages/PrivacyConsent' in routes and 'pages/PrivacyPolicy' in routes
print('PASS: complete local/website policies in Chinese and English, consent and permanent routes')
