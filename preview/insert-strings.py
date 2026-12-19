import json
import sys

path = 'Apelin/Resources/Localizable.xcstrings'
data = json.load(open('preview/model-group-strings.json'))
src = open(path).read()
doc = json.loads(src)
have = doc['strings']
order = ['ar', 'de', 'es', 'fr', 'it', 'ja', 'ko', 'pt-BR', 'ru', 'vi', 'zh-Hans', 'zh-Hant']
inserted = 0
for key, langs in data.items():
    if key in have:
        print('skip existing:', key[:40])
        continue
    missing = [l for l in order if l not in langs]
    if missing:
        sys.exit('missing translations for %s: %s' % (key[:40], missing))
    localizations = {}
    for lang in order:
        localizations[lang] = {'stringUnit': {'state': 'translated', 'value': langs[lang]}}
    entry = {'extractionState': 'manual', 'localizations': localizations}
    body = json.dumps(entry, ensure_ascii=False, indent=2)
    body = '\n'.join('    ' + line for line in body.splitlines())
    block = '    %s: %s,\n' % (json.dumps(key, ensure_ascii=False), body.lstrip())
    marker = '  "strings": {\n'
    at = src.index(marker) + len(marker)
    src = src[:at] + block + src[at:]
    inserted += 1
open(path, 'w').write(src)
json.loads(src)
print('inserted', inserted)
