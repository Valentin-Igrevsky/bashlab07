#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"
for tool in docker curl semgrep checkov dependency-check python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "Missing tool: $tool" >&2; exit 1; }
done
if docker compose version >/dev/null 2>&1; then
  COMPOSE=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE=(docker-compose)
else
  echo 'Docker Compose not found' >&2
  exit 1
fi
test -f sast/custom-rules.yml
test -f sca/suppressions-task11.xml
compgen -G 'sca/lib/*.jar' >/dev/null || { echo 'No JARs in sca/lib; complete task 6 first' >&2; exit 1; }
mkdir -p sast sca/dependency-check-report reports
if [ -d sast/checkov-report.json ]; then
  mv sast/checkov-report.json "reports/checkov-report-directory-$(date +%Y%m%d-%H%M%S)"
fi

"${COMPOSE[@]}" -f docker-compose.yml up -d --build
ready=false
for attempt in {1..30}; do
  if curl --fail --silent --max-time 3 http://127.0.0.1:8080/ >/dev/null; then
    ready=true
    break
  fi
  sleep 2
done
if [ "$ready" != true ]; then
  "${COMPOSE[@]}" -f docker-compose.yml logs --tail=80
  echo 'Application did not become ready' >&2
  exit 1
fi
"${COMPOSE[@]}" -f docker-compose.yml ps

# The rule-test fixture is intentionally vulnerable; scan the application.
semgrep --config sast/semgrep-rules.yml --config sast/custom-rules.yml \
  --metrics=off --error --json --output sast/semgrep-report.json vulnerable-app/
checkov --framework dockerfile --file vulnerable-app/Dockerfile \
  --skip-download --output json > sast/checkov-report.json

# Maven was covered in task 6. Keep the final combined Java/Python CLI report
# separate from Maven's Java-only output, and retain the precise FP suppression.
dependency-check --project lab07-final \
  --scan "$ROOT_DIR/vulnerable-app" --scan "$ROOT_DIR/sca/lib" \
  --enableExperimental --disableOssIndex \
  --data "$HOME/.dependency-check-data" --noupdate \
  --suppression "$ROOT_DIR/sca/suppressions-task11.xml" \
  --format HTML --format JSON --out "$ROOT_DIR/sca/dependency-check-report"

bash sca/generate_unified_report.sh
python3 - <<'PY'
import json
from pathlib import Path
p = Path('sca/unified-reports/unified-report.json')
r = json.loads(p.read_text())
if r['semgrep']['findings_count'] != 0 or r['checkov']['failed'] != 0:
    raise SystemExit('FAIL: SAST findings remain')
if r['dependency_check']['findings_count'] <= 0:
    raise SystemExit('FAIL: expected the intentionally retained SCA findings')
print('PASS: no SAST findings; SCA findings are present; reports contain analyzed files/dependencies')
PY
echo 'Reports: sca/unified-reports/'
