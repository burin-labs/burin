#!/usr/bin/env python3
"""One admission contract for source-candidate manifests and native selection."""
import argparse
import hashlib
import io
import json
import re
import sys
import zipfile


# Parity-tested against ACTIONS_ACTIVE_RUN_STATUSES in scripts/lib/github-actions-state.ts.
ACTIVE_RUN_STATUSES = ('queued', 'in_progress', 'waiting', 'requested', 'pending', 'action_required')


class ForeignRehearsalAttempt(ValueError):
    """A verified archive belongs to a different attempt of this producer."""


def producer_has_measured_state(run):
    return ((run.get('status') in ACTIVE_RUN_STATUSES and run.get('conclusion') is None)
            or (run.get('status') == 'completed' and run.get('conclusion') in ('success', 'failure')))


def require(condition, message):
    if not condition:
        raise ValueError(message)


def rehearsal_selection(evidence, revision, target, run_id, attempt):
    run, census, artifacts = (evidence[key] for key in ('run', 'jobs', 'artifacts'))
    require(str(run.get('id')) == run_id and str(run.get('run_attempt')) == attempt,
            'rehearsal producer run or attempt differs')
    require(run.get('repository', {}).get('full_name') == 'burin-labs/harn'
            and isinstance(run.get('repository', {}).get('id'), int)
            and run['repository']['id'] > 0
            and run.get('head_repository', {}).get('full_name') == 'burin-labs/harn'
            and run['head_repository'].get('id') == run['repository']['id']
            and run.get('head_sha') == revision
            and run.get('path') == '.github/workflows/build-release-binaries.yml'
            and ((run.get('event') in ('push', 'workflow_dispatch')
                  and run.get('head_branch') == 'main')
                 or (run.get('event') == 'merge_group'
                     and run.get('head_branch', '').startswith('gh-readonly-queue/main/'))),
            'foreign rehearsal producer')
    # Completed archive and manifest uploads below own this evidence. A later
    # consumer failure does not invalidate their source, attempt or digests.
    require(producer_has_measured_state(run), 'rehearsal producer is cancelled or unmeasured')
    jobs = census.get('jobs', [])
    require(len(jobs) > 0 and census.get('total_count') == len(jobs)
            and len({job['id'] for job in jobs}) == len(jobs), 'partial rehearsal job census')
    require(all(job.get('run_id') == run['id'] and job.get('run_attempt') == run['run_attempt']
                and job.get('head_sha') == revision for job in jobs),
            'rehearsal job belongs to another attempt')

    def require_completed_upload(job_name, step_name):
        selected = [job for job in jobs if job.get('name') == job_name]
        require(len(selected) == 1, 'missing or duplicate rehearsal job: ' + job_name)
        job = selected[0]
        require(job.get('status') == 'completed' and job.get('conclusion') == 'success',
                'rehearsal producer job did not succeed: ' + job_name)
        selected = [step for step in job.get('steps', []) if step.get('name') == step_name]
        require(len(selected) == 1, 'missing or duplicate rehearsal upload: ' + step_name)
        step = selected[0]
        require(step.get('status') == 'completed' and step.get('conclusion') == 'success'
                and isinstance(step.get('started_at'), str)
                and isinstance(step.get('completed_at'), str)
                and step['started_at'] <= step['completed_at'], 'unmeasured rehearsal upload')

    require_completed_upload('Build ' + target, 'Upload candidate archive ('
                             + ('windows' if 'windows' in target else 'unix') + ')')
    require_completed_upload('Assemble candidate manifest', 'Upload candidate manifest')
    uploads = artifacts.get('artifacts', [])
    require(len(uploads) > 0 and artifacts.get('total_count') == len(uploads)
            and len({item['id'] for item in uploads}) == len(uploads),
            'partial rehearsal artifact census')

    def select(name):
        selected = [item for item in uploads if item.get('name') == name]
        require(len(selected) > 0, 'missing rehearsal artifact: ' + name)
        for item in selected:
            origin = item.get('workflow_run', {})
            require(origin.get('id') == run['id'] and origin.get('head_sha') == revision
                    and origin.get('repository_id') == run['repository']['id']
                    and origin.get('head_repository_id') == run['repository']['id'],
                    'rehearsal artifact source or repository differs')
            require(item.get('expired') is False and item.get('size_in_bytes', 0) > 0
                    and isinstance(item.get('created_at'), str)
                    and re.fullmatch(r'sha256:[0-9a-f]{64}', item.get('digest', '')),
                    'rehearsal artifact is expired or unmeasured')
        return [{'id': str(item['id']), 'digest': item['digest'].split(':')[1]} for item in selected]

    # Artifact service and runner clocks can disagree. The downloaded archive's
    # verified signing certificate, not wall-clock containment, owns attempt identity.
    return {'manifests': select('candidate-manifest-' + revision),
            'archives': select('harn-' + target), 'sourceRef': 'refs/heads/' + run['head_branch']}


def verify_rehearsal_attestation(receipts, revision, target, filename, digest, run_id, attempt, source_ref):
    repository = 'burin-labs/harn'
    repository_uri = 'https://github.com/' + repository
    workflow = '.github/workflows/build-release-binaries.yml'
    signer = repository + '/' + workflow + '@' + source_ref
    run_uri = repository_uri + '/actions/runs/' + run_id
    require(isinstance(receipts, list) and len(receipts) > 0,
            'rehearsal archive has no verified attestation')
    other_attempt = False
    for receipt in receipts:
        result = receipt.get('verificationResult', {})
        certificate = result.get('signature', {}).get('certificate', {})
        statement = result.get('statement', {})
        predicate = statement.get('predicate', {})
        signed_attempt = predicate.get('workflow', {}).get('runAttempt')
        if (certificate.get('issuer') == 'https://token.actions.githubusercontent.com'
                and certificate.get('sourceRepositoryURI') == repository_uri
                and certificate.get('sourceRepositoryDigest') == revision
                and certificate.get('sourceRepositoryRef') == source_ref
                and certificate.get('buildSignerURI') == 'https://github.com/' + signer
                and certificate.get('buildSignerDigest') == revision
                and isinstance(signed_attempt, str)
                and re.fullmatch('[1-9][0-9]*', signed_attempt)
                and certificate.get('runInvocationURI') == run_uri + '/attempts/' + signed_attempt
                and isinstance(result.get('verifiedTimestamps'), list)
                and len(result['verifiedTimestamps']) > 0
                and statement.get('subject') == [{'name': filename, 'digest': {'sha256': digest}}]
                and statement.get('predicateType') == 'https://harnlang.com/attestations/release-archive/v1'
                and predicate.get('schemaVersion') == 'harn.release_archive_provenance.v1'
                and predicate.get('phase') == 'candidate'
                and predicate.get('repository') == repository
                and predicate.get('sourceCommit') == revision
                and predicate.get('target') == target
                and predicate.get('archive') == filename
                and predicate.get('sha256') == digest
                and predicate.get('buildPolicy') == {'workflow': workflow, 'ref': signer, 'revision': revision}
                and predicate.get('workflow') == {'runId': run_id, 'runAttempt': signed_attempt,
                                                  'job': 'build', 'url': run_uri}):
            if signed_attempt == attempt:
                return
            other_attempt = True
    if other_attempt:
        raise ForeignRehearsalAttempt('rehearsal archive signed producer attempt differs')
    raise ValueError('rehearsal archive signed source, target, producer or attempt differs')


def stream_digest(stream):
    digest = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024 * 1024), b''):
        digest.update(chunk)
    return digest.hexdigest()


def archive_digest(manifest, revision, target, filename, signing_policy):
    if (manifest.get('schemaVersion') != 'burin-labs.candidate_manifest.v1'
            or manifest.get('repository') != 'burin-labs/harn'
            or manifest.get('sourceCommit', '').lower() != revision.lower()):
        raise ValueError('candidate identity differs')
    matches = [artifact for artifact in manifest.get('artifacts', [])
               if artifact.get('kind') == 'archive' and artifact.get('target') == target
               and artifact.get('file') == filename]
    if len(matches) != 1:
        raise ValueError('candidate archive missing or ambiguous: ' + target)
    artifact = matches[0]
    if artifact.get('attestationPredicateType') != 'https://harnlang.com/attestations/release-archive/v1':
        raise ValueError('candidate archive provenance missing: ' + target)
    if signing_policy == 'darwin' and (artifact.get('signingStatus') != 'signed'
                                      or artifact.get('notarizationStatus') != 'notarized'):
        raise ValueError('candidate archive unsigned or unnotarized: ' + target)
    digest = artifact.get('sha256', '').lower()
    if not re.fullmatch('[0-9a-f]{64}', digest):
        raise ValueError('candidate archive digest unreadable: ' + target)
    return digest


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--revision')
    parser.add_argument('--rehearsal-selection', nargs=3, metavar=('TARGET', 'RUN', 'ATTEMPT'))
    parser.add_argument('--producer-identity', nargs=2, metavar=('RUN', 'ATTEMPT'))
    parser.add_argument('--verify-rehearsal-attestation', nargs=6,
                        metavar=('TARGET', 'FILE', 'SHA256', 'RUN', 'ATTEMPT', 'SOURCE_REF'))
    parser.add_argument('--archive', nargs=3, action='append',
                        metavar=('TARGET', 'FILE', 'SIGNING_POLICY'))
    parser.add_argument('--zip-sha256')
    parser.add_argument('--digest-only', action='store_true')
    parser.add_argument('--verify-archive-zip', nargs=3, metavar=('PATH', 'FILE', 'SHA256'))
    args = parser.parse_args()
    if args.verify_rehearsal_attestation:
        require(args.revision is not None and re.fullmatch('[0-9a-f]{40}', args.revision),
                'invalid rehearsal revision')
        verify_rehearsal_attestation(json.load(sys.stdin), args.revision,
                                    *args.verify_rehearsal_attestation)
        return
    if args.rehearsal_selection:
        target, run_id, attempt = args.rehearsal_selection
        require(args.revision is not None and re.fullmatch('[0-9a-f]{40}', args.revision)
                and re.fullmatch('[1-9][0-9]*', run_id)
                and re.fullmatch('[1-9][0-9]*', attempt), 'invalid rehearsal identity')
        print(json.dumps(rehearsal_selection(json.load(sys.stdin), args.revision, target, run_id, attempt)))
        return
    if args.verify_archive_zip:
        upload_path, filename, expected = args.verify_archive_zip
        if not args.zip_sha256 or not re.fullmatch('[0-9a-f]{64}', expected):
            raise ValueError('archive verification requires both upload and archive digests')
        with open(upload_path, 'rb') as upload:
            if stream_digest(upload) != args.zip_sha256:
                raise ValueError('candidate archive upload digest differs')
        with zipfile.ZipFile(upload_path) as archive:
            if archive.namelist().count(filename) != 1:
                raise ValueError('candidate archive missing or ambiguous in upload')
            with archive.open(filename) as member:
                actual = stream_digest(member)
        if actual != expected:
            raise ValueError('candidate archive bytes differ from manifest')
        print(actual)
        return
    if not args.revision or not args.archive:
        raise ValueError('manifest admission requires a revision and archives')
    raw = sys.stdin.buffer.read()
    if args.zip_sha256:
        if hashlib.sha256(raw).hexdigest() != args.zip_sha256:
            raise ValueError('candidate manifest upload digest differs')
        with zipfile.ZipFile(io.BytesIO(raw)) as archive:
            if archive.namelist().count('candidate-manifest.json') != 1:
                raise ValueError('candidate manifest missing or ambiguous in upload')
            raw = archive.read('candidate-manifest.json')
    manifest = json.loads(raw)
    if args.producer_identity:
        run_id, attempt = args.producer_identity
        # A rerun of failed jobs carries the manifest job forward, so the manifest
        # names the earlier attempt that executed it, as Harn's assembler allows.
        manifest_attempt = manifest.get('runAttempt')
        require(manifest.get('runId') == run_id and isinstance(manifest_attempt, str)
                and re.fullmatch('[1-9][0-9]*', manifest_attempt)
                and int(manifest_attempt) <= int(attempt),
                'candidate manifest producer differs')
    digests = {target: archive_digest(manifest, args.revision, target, filename, policy)
               for target, filename, policy in args.archive}
    if args.digest_only:
        if len(digests) != 1:
            raise ValueError('digest-only requires exactly one archive')
        print(next(iter(digests.values())))
    else:
        print(json.dumps({'sourceCommit': args.revision.lower(), 'archiveDigests': digests}))


if __name__ == '__main__':
    try:
        main()
    except ForeignRehearsalAttempt as error:
        print('candidate manifest refused: ' + str(error), file=sys.stderr)
        sys.exit(3)
    except (ValueError, TypeError, AttributeError, KeyError, OSError, zipfile.BadZipFile) as error:
        print('candidate manifest refused: ' + str(error), file=sys.stderr)
        sys.exit(1)
