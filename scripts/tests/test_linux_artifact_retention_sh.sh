#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/linux-retention-test.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
mkdir -p "$scratch/bin"
cat > "$scratch/bin/gh" <<'PY'
#!/usr/bin/env python3
import datetime, json, os, pathlib, sys
args = sys.argv[1:]
root = pathlib.Path(os.environ['RETENTION_TEST_ROOT'])
case = os.environ['RETENTION_TEST_CASE']
with (root / 'calls').open('a') as f:
    f.write(json.dumps(args) + '\n')
def emit(value):
    print(json.dumps(value))
    sys.exit(0)
def artifact(i):
    branch = 'gh-readonly-queue/main/pr-1-abc' if case == 'merge-queue' and i == 42 else 'main'
    created = (datetime.datetime(2026, 1, 1) + datetime.timedelta(days=i)).isoformat() + 'Z'
    return dict(id=i, name='burin-linux', expired=False, size_in_bytes=1024,
                created_at=created, workflow_run=dict(id=i*10, head_branch=branch, head_sha='a'*40))
count = 53 if case == 'budget' else 42 if case == 'merge-queue' else 41
endpoint = next((arg.lstrip('/') for arg in args if arg.lstrip('/').startswith('repos/')), '')
if args[:2] == ['run', 'list']:
    emit([dict(databaseId=(2 if case == 'merge-queue' else count)*10, headSha='a'*40)])
if args[:1] != ['api']:
    sys.exit(91)
if '/actions/artifacts?' in endpoint:
    ids = range(1, count+1) if '--slurp' in args else range(count, 0, -1)
    rows = [artifact(i) for i in ids]
    unsettled = root / 'unsettled'
    drift = case == 'incomplete' or (case == 'settles' and not unsettled.exists())
    unsettled.touch()
    page = dict(total_count=len(rows)+drift, artifacts=rows)
    emit([page] if '--slurp' in args else page)
if '/actions/runs?' in endpoint:
    active = [dict(id=40, status='in_progress')] if (case == 'active' or (root / 'late-consumer').exists()) and 'status=in_progress' in endpoint else []
    emit([dict(total_count=len(active), workflow_runs=active)])
if '/actions/workflows/' in endpoint:
    if case == 'late-consumer': (root / 'late-consumer').touch()
    filename = endpoint.rsplit('/', 1)[1]
    emit(dict(id=99 if filename == 'ci-pr.yml' else 88, path='.github/workflows/' + filename))
if '/contents/scripts/config/owned-pr-workflows.json?' in endpoint:
    if case == 'missing-registry': sys.exit(1)
    print(pathlib.Path(os.environ['RETENTION_TEST_REGISTRY']).read_text())
    sys.exit(0)
if '/actions/runs/' in endpoint:
    path = '.github/workflows/ci-pr.yml' if case == 'owned-producer' else '.github/workflows/ci.yml'
    if case == 'wrong-workflow': path = '.github/workflows/ci-pr-golden.yml'
    emit(dict(id=int(endpoint.rsplit('/', 1)[1]), head_sha='a'*40,
              status='in_progress' if case == 'producer-active' else 'completed',
              head_branch='main', event='push', path=path,
              workflow_id=99 if case in ['owned-producer', 'wrong-workflow-id'] else 88))
if '/actions/artifacts/' in endpoint:
    i = int(endpoint.rsplit('/', 1)[1])
    mark = root / f'deleted-{i}'
    if 'DELETE' in args:
        if case == 'delete-fails':
            sys.exit(1)
        mark.touch()
        sys.exit(0)
    if mark.exists():
        print('HTTP/2 403 Forbidden' if case == 'unverified' else 'HTTP/2 404 Not Found')
        sys.exit(1)
    emit(artifact(i))
sys.exit(92)
PY
chmod +x "$scratch/bin/gh"
for case in dry-run apply incomplete settles merge-queue active producer-active unverified delete-fails budget late-consumer owned-producer wrong-workflow wrong-workflow-id missing-registry; do
  lane="$scratch/$case"
  mkdir -p "$lane"
  args=()
  if [[ "$case" != dry-run ]]; then args=(-- --apply); fi
  result=0
  PATH="$scratch/bin:$PATH" RETENTION_TEST_ROOT="$lane" RETENTION_TEST_CASE="$case" \
    RETENTION_TEST_REGISTRY="$root/scripts/config/owned-pr-workflows.json" \
    GITHUB_RUN_ID= \
    "$root/scripts/harnw" run --no-sandbox "$root/scripts/retain-linux-artifacts.harn" "${args[@]}" \
    > "$lane/output" 2> "$lane/error" || result=$?
  python3 - "$lane" "$case" "$result" <<'PY'
import json, pathlib, sys
lane, case, code = pathlib.Path(sys.argv[1]), sys.argv[2], int(sys.argv[3])
calls = [json.loads(x) for x in (lane/'calls').read_text().splitlines()]
deletes = [x for x in calls if 'DELETE' in x]
if case == 'incomplete':
    assert code != 0 and not deletes
    report = json.loads((lane/'output').read_text())
    assert report['state'] == 'refused' and report['counts']['selected'] is None
    assert 'incomplete or empty inventory' in report['failed'][0]['reason']
    # A census that never settles is re-read a bounded number of times.
    assert len([x for x in calls if '--paginate' in x and any('/actions/artifacts?' in a for a in x)]) == 3
else:
    report = json.loads((lane/'output').read_text())
    if case in ['producer-active', 'unverified', 'delete-fails', 'late-consumer', 'wrong-workflow', 'wrong-workflow-id', 'missing-registry']:
        assert code != 0 and report['counts']['failed'] == 1 and report['removed'] == []
        assert len(deletes) == (1 if case in ['unverified', 'delete-fails'] else 0)
    else:
        assert code == 0 and report['counts']['failed'] == 0, (case, code, report, (lane/'error').read_text())
        expected = 10 if case == 'budget' else 1 if case in ['apply', 'settles', 'merge-queue', 'owned-producer'] else 0
        assert len(deletes) == expected == report['counts']['removed']
        assert report['removed_bytes'] == expected * 1024
        if case == 'budget': assert report['pending'] == [11, 12, 13]
        if case == 'active': assert report['selected'] == [] and report['pending'] == [1]
        if case == 'merge-queue':
            # The newest artifact is a merge-queue build: it is neither deleted
            # nor kept as the last available main build.
            assert report['foreign'] == [42] and report['selected'] == [1]
            assert report['counts']['foreign'] == 1
    assert (53 if case == 'budget' else 41) in report['protected']
print('PASS', case)
PY
done
