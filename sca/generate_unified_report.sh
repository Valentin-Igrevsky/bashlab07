#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 - "$ROOT_DIR" <<'PY'
import csv
import html
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

root = Path(sys.argv[1])
out = root / 'sca/unified-reports'
out.mkdir(parents=True, exist_ok=True)

def load(relative):
    path = root / relative
    if not path.is_file():
        raise SystemExit(f'Missing report (expected a file): {path}')
    with path.open(encoding='utf-8') as stream:
        data = json.load(stream)
    if not isinstance(data, dict):
        raise SystemExit(f'Expected a JSON object: {path}')
    return data

sg = load('sast/semgrep-report.json')
ck = load('sast/checkov-report.json')
dc = load('sca/dependency-check-report/dependency-check-report.json')
if sg.get('errors'):
    raise SystemExit('Semgrep reported errors; inspect sast/semgrep-report.json')
if not sg.get('paths', {}).get('scanned'):
    raise SystemExit('Semgrep scanned no files')
if ck.get('summary', {}).get('parsing_errors', 0) or ck.get('results', {}).get('parsing_errors'):
    raise SystemExit('Checkov reported parsing errors')
summary = ck.get('summary', {})
if sum(summary.get(k, 0) for k in ('passed', 'failed', 'skipped')) == 0:
    raise SystemExit('Checkov executed no checks')
if not dc.get('dependencies'):
    raise SystemExit('Dependency-Check analyzed no dependencies')

findings = []
for item in sg.get('results', []):
    extra = item.get('extra', {})
    findings.append(['Semgrep', item.get('check_id', ''), extra.get('severity') or 'UNSPECIFIED',
                     item.get('path', ''), item.get('start', {}).get('line', ''), extra.get('message', '')])
for item in ck.get('results', {}).get('failed_checks', []):
    lines = item.get('file_line_range') or ['']
    findings.append(['Checkov', item.get('check_id', ''), item.get('severity') or 'UNSPECIFIED',
                     item.get('file_path', ''), lines[0], item.get('check_name', '')])
sca_count = 0
unique_cves = set()
for dep in dc.get('dependencies', []):
    for vuln in dep.get('vulnerabilities', []):
        sca_count += 1
        unique_cves.add(vuln.get('name', ''))
        findings.append(['Dependency-Check', vuln.get('name', ''), vuln.get('severity') or 'UNSPECIFIED',
                         dep.get('fileName') or dep.get('filePath', ''), '', vuln.get('description', '')])

unified = {
    'timestamp': datetime.now(timezone.utc).isoformat(),
    'semgrep': {'findings_count': len(sg.get('results', [])), 'results': sg.get('results', []),
                'errors_count': len(sg.get('errors', [])), 'scanned': sg.get('paths', {}).get('scanned', [])},
    'checkov': {'passed': summary.get('passed', 0), 'failed': summary.get('failed', 0),
                'skipped': summary.get('skipped', 0), 'parsing_errors': summary.get('parsing_errors', 0),
                'failed_checks': ck.get('results', {}).get('failed_checks', [])},
    'dependency_check': {'dependencies_count': len(dc['dependencies']), 'findings_count': sca_count,
                         'unique_vulnerabilities_count': len(unique_cves), 'dependencies': dc['dependencies']},
}
(out / 'unified-report.json').write_text(json.dumps(unified, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
headers = ['Tool', 'Type / ID', 'Severity', 'File / Component', 'Line', 'Description']
with (out / 'unified-report.csv').open('w', encoding='utf-8-sig', newline='') as stream:
    writer = csv.writer(stream)
    writer.writerow(headers)
    writer.writerows(findings)
def esc(value):
    return html.escape(str(value), quote=True)
table_head = ''.join(f'<th>{esc(cell)}</th>' for cell in headers)
table_body = ''.join('<tr>' + ''.join(f'<td>{esc(cell)}</td>' for cell in row) + '</tr>' for row in findings)
page = f'''<!doctype html>
<html lang="ru"><meta charset="utf-8"><title>Lab07 security report</title>
<style>body{{font:16px sans-serif;margin:2rem}}table{{border-collapse:collapse;width:100%}}td,th{{border:1px solid #ccc;padding:.5rem;text-align:left;vertical-align:top}}td:last-child{{max-width:45rem;overflow-wrap:anywhere}}</style>
<h1>Lab07 security report</h1>
<p>Semgrep findings: {unified['semgrep']['findings_count']}; Checkov failed: {unified['checkov']['failed']};
SCA dependencies: {len(dc['dependencies'])}; SCA findings (component, CVE): {sca_count}; unique vulnerabilities: {len(unique_cves)}.</p>
<table><thead><tr>{table_head}</tr></thead><tbody>{table_body}</tbody></table></html>'''
(out / 'unified-report.html').write_text(page, encoding='utf-8')
print(json.dumps({
    'semgrep_findings': unified['semgrep']['findings_count'],
    'checkov_failed': unified['checkov']['failed'],
    'sca_dependencies': len(dc['dependencies']), 'sca_findings': sca_count,
    'sca_unique_vulnerabilities': len(unique_cves), 'output': str(out),
}, ensure_ascii=False, indent=2))
PY
