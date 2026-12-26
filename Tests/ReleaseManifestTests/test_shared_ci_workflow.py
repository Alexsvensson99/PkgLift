"""Mutate the real CI contract to prove shared compilation remains fail closed."""
import copy
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = Path('.github/workflows/positive-e2e.yml')


class SharedCIWorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        result = subprocess.run(
            ['ruby', '-ryaml', '-rjson', '-e',
             'puts JSON.generate(YAML.safe_load(File.read(ARGV[0]), aliases: true))',
             str(ROOT / WORKFLOW)], capture_output=True, text=True, check=True)
        cls.workflow = json.loads(result.stdout)
        if "true" in cls.workflow:
            cls.workflow["on"] = cls.workflow.pop("true")

    def validate(self, mutation=None, duplicate=False):
        with tempfile.TemporaryDirectory(prefix='pkglift-ci-policy-') as directory:
            root = Path(directory)
            shutil.copytree(ROOT / '.github', root / '.github')
            shutil.copytree(ROOT / 'Registry', root / 'Registry')
            (root / 'Scripts').mkdir()
            for name in ('validate-repository-yaml.rb', 'run-pinned-pilot.sh'):
                shutil.copy2(ROOT / 'Scripts' / name, root / 'Scripts' / name)
            workflow = copy.deepcopy(self.workflow)
            if mutation:
                mutation(workflow)
            # JSON is valid YAML and keeps tests independent of a Python YAML dependency.
            (root / WORKFLOW).write_text(json.dumps(workflow, indent=2))
            if duplicate:
                (root / '.github/workflows/build.yml').write_text('name: Duplicate\n')
            return subprocess.run(['ruby', 'Scripts/validate-repository-yaml.rb'],
                                  cwd=root, capture_output=True, text=True)

    def reject(self, mutation, diagnostic):
        result = self.validate(mutation)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(diagnostic, result.stderr)

    def test_current_shared_workflow_passes(self):
        result = self.validate()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_duplicate_entrypoint_is_rejected(self):
        result = self.validate(duplicate=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('duplicate ordinary CI entrypoint', result.stderr)

    def test_missing_or_conditional_producer_is_rejected(self):
        self.reject(lambda w: w['jobs'].pop('build_pilot_toolchain'), 'missing heavy job')
        self.reject(lambda w: w['jobs']['build_pilot_toolchain'].update({'if': 'false'}),
                    'must run unconditionally')

    def test_each_actual_compilation_test_and_registry_command_is_required(self):
        for command in ('swift build -j 2', 'swift test -j 2',
                        'swift run --skip-build pkglift registry validate',
                        'swift build -c release -j 2 --arch arm64'):
            with self.subTest(command=command):
                def mutate(w):
                    for step in w['jobs']['build_pilot_toolchain']['steps']:
                        if 'run' in step:
                            step['run'] = step['run'].replace(command, 'echo omitted')
                self.reject(mutate, 'producer must run')

    def test_producer_step_failure_cannot_be_ignored(self):
        def mutate(w):
            step = next(s for s in w['jobs']['build_pilot_toolchain']['steps']
                        if 'swift test -j 2' in s.get('run', ''))
            step['continue-on-error'] = True
        self.reject(mutate, 'producer steps must run unconditionally and fail closed')

    def test_gate_cannot_be_missing_skipped_or_accept_failure(self):
        for job in ('test', 'registry_gate', 'pinned_gate', 'gate'):
            with self.subTest(job=job):
                self.reject(lambda w: w['jobs'].pop(job), 'missing required stable gate')
                self.reject(lambda w: w['jobs'][job].update({'if': 'false'}), 'must use always()')
                def mutate(w):
                    for step in w['jobs'][job]['steps']:
                        if 'run' in step:
                            step['run'] = step['run'].replace("== 'success'", "!= 'failure'")
                self.reject(mutate, 'must require successful')

    def test_gate_must_depend_on_producer_and_cannot_ignore_failed_shell(self):
        self.reject(lambda w: w['jobs']['gate'].update({'needs': ['migrate-and-build']}),
                    'must require heavy job')
        def mutate(w):
            for step in w['jobs']['test']['steps']:
                if 'run' in step:
                    step['run'] = step['run'].replace('set -euo pipefail', 'set +e')
        self.reject(mutate, 'must require successful')

    def test_required_validation_cannot_be_path_filtered(self):
        key = 'on' if 'on' in self.workflow else 'true'
        self.reject(lambda w: w[key].update({'pull_request': {'paths': ['Sources/**']}}),
                    'without path filters')

    def test_each_consumer_requires_current_run_artifact(self):
        for job in ('analyze', 'migrate-and-build', 'registry_consumers',
                    'partial_migrations'):
            with self.subTest(job=job):
                def mutate(w):
                    step = next(s for s in w['jobs'][job]['steps']
                                if s.get('uses', '').startswith('actions/download-artifact@'))
                    step['with']['run-id'] = '123'
                self.reject(mutate, "must download this run's shared artifact")

    def test_each_consumer_must_verify_every_evidence_field(self):
        fields = ('ARCHIVE_SHA256', 'BINARY_SHA256', 'PRODUCER_ATTEMPT',
                  'REPOSITORY', 'RUN_ID', 'SOURCE_SHA')
        for job in ('analyze', 'migrate-and-build', 'registry_consumers',
                    'partial_migrations'):
            for field in fields:
                with self.subTest(job=job, field=field):
                    def mutate(w):
                        step = next(s for s in w['jobs'][job]['steps']
                                    if 'Scripts/verify-pilot-artifact.py' in s.get('run', ''))
                        step['env'].pop('PKGLIFT_EXPECTED_' + field)
                    self.reject(mutate, 'must verify all artifact identity')

    def test_verification_cannot_be_skipped_or_moved_after_pilot(self):
        def conditional(w):
            step = next(s for s in w['jobs']['migrate-and-build']['steps']
                        if 'Scripts/verify-pilot-artifact.py' in s.get('run', ''))
            step['if'] = 'false'
        self.reject(conditional, 'artifact and pilot steps must fail closed')
        def reordered(w):
            steps = w['jobs']['migrate-and-build']['steps']
            verifier = next(s for s in steps if 'Scripts/verify-pilot-artifact.py' in s.get('run', ''))
            steps.remove(verifier)
            steps.append(verifier)
        self.reject(reordered, 'must verify the downloaded artifact before running pilots')

    def test_partial_migration_job_is_bounded_to_reviewed_cases_and_toolchain(self):
        mutations = (
            (lambda w: w['jobs']['partial_migrations']['strategy'].update({'fail-fast': True}),
             'partial migration matrix must be fail-fast false'),
            (lambda w: w['jobs']['partial_migrations']['strategy'].update({'max-parallel': 2}),
             'partial migration matrix must be fail-fast false'),
            (lambda w: w['jobs']['partial_migrations']['strategy']['matrix']['include'].pop(),
             'partial migration matrix must contain exactly'),
            (lambda w: w['jobs']['partial_migrations']['strategy']['matrix'].update(
                {'exclude': [{'case': 'PartialMixed'}]}),
             'partial migration matrix must contain exactly'),
            (lambda w: w['jobs']['partial_migrations'].update({'runs-on': 'ubuntu-24.04'}),
             'partial migrations must use macos-15 with Xcode 16.4'),
            (lambda w: w['jobs']['partial_migrations']['env'].update({'DEVELOPER_DIR': '/Applications/Xcode.app'}),
             'partial migrations must use macos-15 with Xcode 16.4'),
            (lambda w: w['jobs']['partial_migrations'].update({'needs': ['other-job']}),
             'partial migrations must depend only on the shared pilot producer'),
        )
        for mutation, diagnostic in mutations:
            with self.subTest(diagnostic=diagnostic):
                self.reject(mutation, diagnostic)

    def test_partial_migration_job_cannot_be_missing_or_conditionally_skipped(self):
        self.reject(lambda w: w['jobs'].pop('partial_migrations'),
                    'missing heavy job "partial_migrations"')
        self.reject(lambda w: w['jobs']['partial_migrations'].update({'if': 'false'}),
                    'heavy job "partial_migrations" must run unconditionally and fail closed')

    def test_partial_migration_uses_exact_artifact_contract_and_command(self):
        def alter_download(w):
            step = next(s for s in w['jobs']['partial_migrations']['steps']
                        if s.get('name') == 'Download Shared PkgLift')
            step['with']['path'] = '${{ runner.temp }}/unverified-artifact'
        self.reject(alter_download, 'exact shared artifact download and verifier')

        def weaken_verifier(w):
            step = next(s for s in w['jobs']['partial_migrations']['steps']
                        if s.get('name') == 'Verify Shared PkgLift')
            step['run'] += ' || true\n'
        self.reject(weaken_verifier, 'exact shared artifact download and verifier')

        def alter_runner(w):
            step = next(s for s in w['jobs']['partial_migrations']['steps']
                        if s.get('name') == 'Verify Partial Migration')
            step['run'] = step['run'].replace('--jobs 2', '--jobs 1')
        self.reject(alter_runner, 'exact bounded pilot command')

    def test_edit_check_is_required_in_both_source_pilots(self):
        for job, name, diagnostic in (
            ('build_pilot_toolchain', 'Run Five-Minute Fixture', 'producer must run'),
            ('partial_migrations', 'Verify Partial Migration', 'exact bounded pilot command'),
        ):
            with self.subTest(job=job):
                def omit_check(workflow):
                    step = next(s for s in workflow['jobs'][job]['steps'] if s.get('name') == name)
                    self.assertIn(' --check-edits', step['run'])
                    step['run'] = step['run'].replace(' --check-edits', '')
                self.reject(omit_check, diagnostic)

    def test_partial_migration_gate_dependency_and_result_cannot_be_removed(self):
        self.reject(
            lambda w: w['jobs']['gate']['needs'].remove('partial_migrations'),
            'must require heavy job "partial_migrations"')

        def misbind_result(w):
            step = w['jobs']['gate']['steps'][0]
            step['env']['PARTIAL_RESULT'] = '${{ needs.migrate-and-build.result }}'
        self.reject(misbind_result, 'must require successful partial_migrations result')

    def test_registry_candidate_cannot_skip_equivalence_or_required_migration(self):
        self.reject(lambda w: w['jobs']['registry_consumers']['strategy']['matrix']['include'].pop(),
                    'registry consumer matrix')
        self.reject(lambda w: w['jobs']['registry_consumers']['strategy']['matrix']['include'][0].update({'phase': 'skip'}),
                    'registry consumer matrix')
        def skip_script(w):
            step = next(s for s in w['jobs']['registry_consumers']['steps'] if s.get('name') == 'Verify Registry Consumer')
            step['run'] = 'echo skipped'
        self.reject(skip_script, 'registry consumer must execute the exact case')
        self.reject(lambda w: w['jobs']['registry_gate'].update({'needs': ['build_pilot_toolchain']}),
                    'must require heavy job')

    def test_required_check_names_cannot_change(self):
        for job in ('build_pilot_toolchain', 'test', 'registry_gate', 'pinned_gate', 'gate'):
            with self.subTest(job=job):
                diagnostic = 'build check name' if job == 'build_pilot_toolchain' else 'stable gate'
                self.reject(lambda w: w['jobs'][job].update({'name': 'wrong-name'}), diagnostic)

    def test_pilot_or_verifier_failure_cannot_be_ignored(self):
        for job in ('analyze', 'migrate-and-build', 'registry_consumers',
                    'partial_migrations'):
            for marker in ('Scripts/verify-pilot-artifact.py',
                           {'analyze': 'Scripts/run-pinned-pilot.sh',
                            'migrate-and-build': 'Scripts/run-positive-e2e-pilot.sh',
                            'registry_consumers': 'Scripts/run-registry-consumer-pilot.py',
                            'partial_migrations': 'Scripts/run-partial-migration-pilot.py'}[job]):
                with self.subTest(job=job, marker=marker):
                    def mutate(w):
                        step = next(s for s in w['jobs'][job]['steps']
                                    if marker in s.get('run', ''))
                        step['continue-on-error'] = True
                    self.reject(mutate, 'artifact and pilot steps must fail closed')

    def test_real_gate_shells_reject_failed_cancelled_missing_and_skipped_results(self):
        for job in ('test', 'registry_gate', 'pinned_gate', 'gate'):
            for step in self.workflow['jobs'][job]['steps']:
                if 'run' not in step:
                    continue
                variables = [key for key, value in step.get('env', {}).items()
                             if '.result' in value]
                self.assertTrue(variables)
                environment = dict(os.environ, **{key: 'success' for key in variables})
                result = subprocess.run(['bash', '-c', step['run']], env=environment,
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                for variable in variables:
                    for status in ('failure', 'cancelled', 'skipped', ''):
                        with self.subTest(job=job, variable=variable, status=status):
                            failed_environment = dict(environment, **{variable: status})
                            result = subprocess.run(['bash', '-c', step['run']],
                                                    env=failed_environment,
                                                    capture_output=True, text=True)
                            self.assertNotEqual(result.returncode, 0, result.stdout)

    def test_header_evidence_pilots_keep_their_exact_inputs(self):
        for case in ('aws_grid_feed_source_only', 'mixed'):
            for key in ('case', 'repository', 'commit', 'root', 'workspace', 'project'):
                with self.subTest(case=case, key=key):
                    def mutate(w):
                        entry = next(e for e in w['jobs']['analyze']['strategy']['matrix']['include']
                                     if e['case'] == case)
                        entry[key] = 'changed'
                    self.reject(mutate, 'must retain its exact reviewed input')

    def test_missing_pilot_case_still_fails(self):
        self.reject(lambda w: w['jobs']['analyze']['strategy']['matrix']['include'].pop(),
                    'missing matrix entry for supported pilot case')


if __name__ == '__main__':
    unittest.main()
