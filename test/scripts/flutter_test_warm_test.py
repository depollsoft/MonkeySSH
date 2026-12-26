import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[2] / 'scripts' / 'flutter_test_warm.py'
spec = importlib.util.spec_from_file_location('flutter_test_warm', SCRIPT)
warm = importlib.util.module_from_spec(spec)
spec.loader.exec_module(warm)

# Speaks the protocol of Flutter's compiler. It records every request, lists the
# sources in sources.txt that it has not listed before, and fails while a file
# named `broken` exists.
FAKE_COMPILER = '''
import pathlib, sys, uuid
root = pathlib.Path(sys.argv[1])
output = sys.argv[sys.argv.index('--output-dill') + 1]
quiet = '--no-print-incremental-dependencies' in sys.argv
listed = set()
log = open(root / 'requests.txt', 'a')
def say(text):
    print(text, flush=True)
while True:
    line = sys.stdin.readline().strip()
    if not line:
        break
    log.write(line + '\\n')
    if line.startswith('recompile '):
        _, uri, end = line.split()
        while (item := sys.stdin.readline().strip()) != end:
            log.write('  ' + item + '\\n')
    elif line.startswith('compile '):
        uri = line.split()[1]
    else:
        if line == 'reject':
            key = uuid.uuid4()
            say(f'result {key}'); say(key)
        log.flush()
        continue
    log.flush()
    broken = (root / 'broken').exists()
    key = uuid.uuid4()
    say(f'result {key}')
    if broken:
        say('a.dart:1:1: Error: broken')
    say(key)
    for source in [uri, *(root / 'sources.txt').read_text().split()]:
        if source not in listed and not quiet:
            listed.add(source)
            say('+' + source)
    pathlib.Path(output).write_text('kernel')
    say(f'{key} {output} {int(broken)}')
'''


@unittest.skipIf(os.name == 'nt', 'Windows uses flutter_test_fast.py')
class CompilerTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        for name in ('lib', 'test', '.dart_tool', 'build/test_warm'):
            (self.root / name).mkdir(parents=True)
        (self.root / '.dart_tool' / 'package_config.json').write_text(json.dumps({'packages': [
            {'name': 'app', 'rootUri': '../', 'packageUri': 'lib/'},
            {'name': 'spaced', 'rootUri': '../third_party/local%20dep/', 'packageUri': 'lib/'},
            {'name': 'elsewhere', 'rootUri': 'file:///opt/elsewhere', 'packageUri': 'lib/'},
        ]}))
        self.library = self.root / 'lib' / 'a.dart'
        self.library.write_text('one')
        self.main = self.root / 'build' / 'test_warm' / 'main.dart'
        self.main.write_text('main')
        self.sources('package:app/a.dart', 'package:elsewhere/b.dart', 'dart:core')
        fake = self.root / 'fake.py'
        fake.write_text(FAKE_COMPILER)
        self.compiler = warm.Compiler(self.root, [
            sys.executable, str(fake), str(self.root),
            '--no-print-incremental-dependencies', '--output-dill', 'x'])
        self.addCleanup(self.compiler.process.stdin.close)
        self.addCleanup(self.compiler.process.stdout.close)
        self.addCleanup(self.compiler.close)
        time.sleep(0.02)

    def sources(self, *uris):
        (self.root / 'sources.txt').write_text('\n'.join(uris))

    def sent(self):
        """Compile and return the files the compiler was told to read again."""
        log = self.root / 'requests.txt'
        before = len(log.read_text().splitlines()) if log.exists() else 0
        kernel, errors = self.compiler.compile(self.main)
        lines = log.read_text().splitlines()[before:]
        return kernel, errors, [line.strip() for line in lines
                                if line.startswith('  ') and line.strip() != self.main.as_uri()]

    def test_only_sends_what_changed(self):
        self.assertTrue(self.sent()[0].is_file())
        self.assertEqual(self.sent()[2], [])
        self.library.write_text('two')
        self.assertEqual(self.sent()[2], ['package:app/a.dart'])
        self.assertEqual(self.sent()[2], [])

    def test_notices_an_edit_that_kept_its_size_and_time(self):
        self.sent()
        before = self.library.stat()
        self.library.write_text('two')
        os.utime(self.library, ns=(before.st_atime_ns, before.st_mtime_ns))
        self.assertEqual(self.sent()[2], ['package:app/a.dart'])

    def test_notices_an_edit_in_a_package_whose_path_is_escaped(self):
        source = self.root / 'third_party' / 'local dep' / 'lib' / 'c.dart'
        source.parent.mkdir(parents=True)
        source.write_text('one')
        time.sleep(0.02)
        self.sources('package:spaced/c.dart')
        self.sent()
        self.assertEqual(self.sent()[2], [])
        source.write_text('two')
        self.assertEqual(self.sent()[2], ['package:spaced/c.dart'])

    def test_notices_a_deleted_file(self):
        self.sent()
        self.library.unlink()
        self.assertEqual(self.sent()[2], ['package:app/a.dart'])

    def test_keeps_sending_an_edit_until_it_compiles(self):
        self.sent()
        self.library.write_text('bad')
        (self.root / 'broken').touch()
        for _ in range(2):
            kernel, errors, sent = self.sent()
            self.assertIsNone(kernel)
            self.assertIn('Error: broken', errors)
            self.assertEqual(sent, ['package:app/a.dart'])
        (self.root / 'broken').unlink()
        self.assertEqual(self.sent()[2], ['package:app/a.dart'])
        self.assertEqual(self.sent()[2], [])

    def test_watches_a_file_first_seen_in_a_failed_compile(self):
        self.sent()
        (self.root / 'lib' / 'new.dart').write_text('new')
        self.sources('package:app/new.dart')
        (self.root / 'broken').touch()
        self.sent()
        (self.root / 'broken').unlink()
        self.assertEqual(self.sent()[2], ['package:app/new.dart'])

    def test_reads_again_what_was_written_during_the_compile(self):
        future = time.time_ns() + 10 ** 12
        os.utime(self.library, ns=(future, future))
        self.sent()
        self.assertEqual(self.sent()[2], ['package:app/a.dart'])

    def test_a_new_compiler_does_not_replace_a_kernel_still_in_use(self):
        first = self.sent()[0]
        self.compiler.runs = 0
        self.assertNotEqual(self.sent()[0], first)
        self.assertTrue(first.is_file())

    def test_notices_a_file_deleted_during_the_compile_that_found_it(self):
        self.sources('package:app/gone.dart')
        self.sent()
        self.assertEqual(self.sent()[2], ['package:app/gone.dart'])

    def test_does_not_trust_a_compiler_that_lists_no_sources(self):
        self.compiler._read_result = lambda: ([], [], [], (str(self.compiler.output), 0))
        with self.assertRaises(RuntimeError):
            self.compiler.compile(self.main)


@unittest.skipIf(os.name == 'nt', 'Windows uses flutter_test_fast.py')
class ArgumentsTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        (self.root / 'test' / 'sub').mkdir(parents=True)
        (self.root / 'test' / 'a_test.dart').write_text('void main() {}')
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(self.root)

    def parse(self, *argv):
        return warm.parse_arguments(list(argv), self.root)

    def test_accepts_a_targeted_run(self):
        args = self.parse('--no-pub', 'test/a_test.dart', '--plain-name', 'x y', '-r', 'expanded')
        self.assertEqual((args.files, args.plain_name), (['test/a_test.dart'], ['x y']))

    def test_leaves_everything_else_to_flutter(self):
        (self.root / 'test' / 'marked_test.dart').write_text("@TestOn('linux')\nlibrary;\n")
        (self.root / 'test' / 'sub' / 'b_test.dart').write_text('void main() {}')
        (self.root / 'test' / 'sub' / 'flutter_test_config.dart').write_text('')
        for argv in (['test/a_test.dart', '--reporter=compact'], ['test/a_test.dart', '-r', 'json'], [], ['test'], ['test/missing_test.dart'], ['test/marked_test.dart'],
                     ['test/sub/b_test.dart'], ['test/a_test.dart', '--coverage'],
                     ['test/a_test.dart', '--update-goldens'], ['test/a_test.dart', '--plain', 'x'],
                     ['test/a_test.dart', '--dart-define=A=1'], ['/etc/hosts']):
            with self.subTest(argv), self.assertRaises(warm.Unsupported):
                self.parse(*argv)

    def test_annotations_for_the_whole_file_go_to_flutter(self):
        for text in ("@t.Timeout(Duration(seconds: 1))", "  @Skip('x')", "@deprecated @Skip('x')", '/* a */ @Skip()', "@ t . Retry(2)"):
            (self.root / 'test' / 'a_test.dart').write_text(f'{text}\nlibrary;\n')
            with self.subTest(text), self.assertRaises(warm.Unsupported):
                self.parse('test/a_test.dart')

    def test_only_accepts_a_configuration_that_names_tags(self):
        config = self.root / 'dart_test.yaml'
        for text in ('', '# note\ntags:\n  windows-ci: {}\n', 'tags:\n  slow:', 'tags:\n' + '  a:\n\n' * 60):
            config.write_text(text)
            self.parse('test/a_test.dart')
        for text in ('run_skipped: true\n', 'tags:\n' + '  a:\n\n' * 60 + 'run_skipped: true\n', 'tags:\n  slow:\n    skip: true\n', 'tags:\n  slow: {skip: true}\n'):
            config.write_text(text)
            with self.subTest(text), self.assertRaises(warm.Unsupported):
                self.parse('test/a_test.dart')

    def test_files_left_when_the_compiler_stops_run_normally(self):
        (self.root / 'test' / 'b_test.dart').write_text('void main() {}')
        args = self.parse('test/a_test.dart', 'test/b_test.dart', '--name', '^a b', '--no-pub', '-j2')
        passed = {'passed': 1, 'skipped': 0, 'failed': 0, 'output': ''}
        for code, want in ((0, 0), (79, 0), (1, 1)):
            with mock.patch.object(warm, 'ask', side_effect=[{'kernel': 'x'}, None]), \
                    mock.patch.object(warm, 'find_flutter_root', return_value=self.root), \
                    mock.patch.object(warm, 'fingerprint', return_value='f'), \
                    mock.patch.object(warm, 'run_test', return_value=passed), \
                    mock.patch.object(warm, 'run_normally', return_value=code) as normal, \
                    mock.patch('builtins.print'):
                self.assertEqual(warm.run_warm(self.root, args), want)
            normal.assert_called_once_with(['--name', '^a b', '--no-pub', '--concurrency=2', 'test/b_test.dart'])

    def test_partial_fallback_keeps_explicit_reporter(self):
        (self.root / 'test' / 'b_test.dart').write_text('void main() {}')
        args = self.parse('test/a_test.dart', 'test/b_test.dart', '-r', 'expanded', '-j1')
        with mock.patch.object(warm, 'ask', side_effect=[{'kernel': 'x'}, None]), \
                mock.patch.object(warm, 'find_flutter_root', return_value=self.root), \
                mock.patch.object(warm, 'run_test', return_value=dict(passed=1, skipped=0, failed=0, output='')), \
                mock.patch.object(warm, 'run_normally', return_value=0) as normal, mock.patch('builtins.print'):
            self.assertEqual(warm.run_warm(self.root, args), 0)
        normal.assert_called_once_with(['--reporter', 'expanded', '--concurrency=1', 'test/b_test.dart'])

    def test_fingerprint_follows_packages_and_the_sdk(self):
        (self.root / 'pubspec.yaml').write_text('')
        (self.root / 'bin' / 'internal').mkdir(parents=True)
        seen = {warm.fingerprint(self.root, self.root)}
        for path in ('pubspec.lock', 'pubspec_overrides.yaml', 'bin/internal/engine.version'):
            (self.root / path).write_text('missing')
            seen.add(warm.fingerprint(self.root, self.root))
        self.assertEqual(len(seen), 4)

    def test_tracks_sdk_updates_before_flutter_rewrites_the_stamps(self):
        sdk = self.root / 'sdk'
        sdk.mkdir()

        def git(*args):
            subprocess.run(['git', '-c', 'user.name=Tester', '-c', 'user.email=test@example.org', *args],
                           cwd=sdk, check=True, capture_output=True)
        git('init', '-q')
        git('commit', '--allow-empty', '-qm', 'one')
        before = warm.fingerprint(self.root, sdk)
        git('commit', '--allow-empty', '-qm', 'two')
        after = warm.fingerprint(self.root, sdk)
        self.assertNotEqual(after, before)
        with mock.patch.dict(os.environ, FLUTTER_PREBUILT_ENGINE_VERSION='override'):
            self.assertNotEqual(warm.fingerprint(self.root, sdk), after)
            with self.assertRaises(warm.Unsupported):
                warm.parse_arguments(['test/a_test.dart'], self.root)

    def test_tracks_an_empty_asset_directory_and_bundle_replacement(self):
        source = self.root / 'assets/new'
        source.mkdir(parents=True)
        built = self.root / warm.ASSET_BUNDLE / 'AssetManifest.bin'
        built.parent.mkdir(parents=True)
        built.write_bytes(b'first')
        seen = {warm.fingerprint(self.root, self.root)}
        (source / 'new.png').write_bytes(b'image')
        seen.add(warm.fingerprint(self.root, self.root))
        built.write_bytes(b'other')
        seen.add(warm.fingerprint(self.root, self.root))
        self.assertEqual(len(seen), 3)

    def test_tracks_previously_empty_asset_directories_outside_assets(self):
        (self.root / 'art').mkdir()
        pubspec = self.root / 'pubspec.yaml'
        pubspec.write_text('flutter:\n  assets:\n    - art/\n')
        before = warm.fingerprint(self.root, self.root)
        (self.root / 'art/logo.png').write_text('image')
        self.assertNotEqual(before, warm.fingerprint(self.root, self.root))
        pubspec.write_text('flutter:\n  assets: [art/]\n')
        with self.assertRaises(warm.Unsupported):
            warm.fingerprint(self.root, self.root)

    def test_unsupported_path_with_a_literal_hash_is_not_a_comment(self):
        spec = self.root / 'pubspec.yaml'
        for entry in ('art#dark/', '"art#dark/"', "'art #dark/'"):
            spec.write_text(f'flutter:\n  assets:\n    - {entry}\n')
            with self.assertRaises(warm.Unsupported):
                warm.fingerprint(self.root, self.root)
        spec.write_text('flutter:\n  assets: # icons\n    - art/ # all icons\n')
        self.assertIn(self.root / 'art', warm.declared_asset_dirs(self.root))

    def test_interrupt_of_wrapper_alone_ends_a_running_tester(self):
        import signal
        tester = self.root / 'tester.py'
        tester.write_text("import pathlib, time\npathlib.Path('ready').touch()\ntime.sleep(15)\n")
        wrapper = """
import os, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import flutter_test_warm as warm
root = Path.cwd()
warm.ask = lambda *args: dict(kernel=str(root / 'a.dill'), command=[sys.executable, 'tester.py'], environment={})
warm.find_flutter_root = lambda: root
warm.socket_path = lambda root: root / 'socket'
args = warm.parse_arguments(['test/a_test.dart'], root)
try:
    warm.run_warm(root, args)
except KeyboardInterrupt:
    sys.exit(130)
"""
        process = subprocess.Popen([sys.executable, '-c', wrapper, str(SCRIPT.parent)], start_new_session=True)
        try:
            deadline = time.monotonic() + 5
            while not (self.root / 'ready').exists():
                self.assertIsNone(process.poll())
                self.assertLess(time.monotonic(), deadline)
                time.sleep(0.02)
            process.send_signal(signal.SIGINT)
            self.assertEqual(process.wait(timeout=3), 130)
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()

    def test_fingerprint_follows_bundled_assets(self):
        (self.root / '.dart_tool').mkdir()
        (self.root / '.dart_tool/package_config.json').write_text(json.dumps({'packages': [
            {'name': 'pack', 'rootUri': '../third_party/theme%20impl/', 'packageUri': 'res/'}]}))
        for name in ('art/my one.png', 'third_party/theme impl/res/x.txt'):
            (self.root / name).parent.mkdir(parents=True)
            (self.root / name).write_text('1')
        for name in ('art/my%20one.png', 'packages/pack/x.txt', 'AssetManifest.bin'):
            built = self.root / 'build' / 'unit_test_assets' / name
            built.parent.mkdir(parents=True, exist_ok=True)
            built.touch()
        (self.root / 'pubspec.yaml').write_text('')
        seen = {warm.fingerprint(self.root, self.root)}
        self.assertEqual(seen, {warm.fingerprint(self.root, self.root)})
        (self.root / 'art' / '2.0x').mkdir()
        for name in ('art/my one.png', 'art/two.png', 'art/2.0x/my one.png', 'third_party/theme impl/res/x.txt'):
            (self.root / name).write_text('22')
            seen.add(warm.fingerprint(self.root, self.root))
        (self.root / 'art' / 'my one.png').unlink()
        seen.add(warm.fingerprint(self.root, self.root))
        self.assertEqual(len(seen), 6)

    def test_unknown_package_assets_require_the_standard_runner(self):
        asset = self.root / warm.ASSET_BUNDLE / 'packages/missing/asset.png'
        asset.parent.mkdir(parents=True)
        asset.touch()
        with self.assertRaises(warm.Unsupported):
            warm.fingerprint(self.root, self.root)

    def test_fingerprint_ignores_a_stamp_written_again(self):
        (self.root / 'pubspec.yaml').write_text('')
        stamp = self.root / 'bin' / 'cache' / 'engine.stamp'
        stamp.parent.mkdir(parents=True)
        stamp.write_text('abc')
        before = warm.fingerprint(self.root, self.root)
        stamp.unlink()
        stamp.write_text('abc')
        os.utime(stamp, (1, 1))
        self.assertEqual(warm.fingerprint(self.root, self.root), before)
        stamp.write_text('def')
        self.assertNotEqual(warm.fingerprint(self.root, self.root), before)


@unittest.skipIf(os.name == 'nt', 'Windows uses flutter_test_fast.py')
class ServersTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(dir='/tmp')
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name).resolve()
        patch = mock.patch.object(warm, 'runtime_dir', return_value=self.folder)
        patch.start()
        self.addCleanup(patch.stop)

    def start(self, name, prepare='lambda root: ([], [], {})', recent=120):
        """Start a server whose preparation is replaced, for its own package."""
        root = self.folder / name
        root.mkdir()
        (root / 'pubspec.yaml').touch()
        code = (
            'import importlib.util, pathlib, sys, time\n'
            f'spec = importlib.util.spec_from_file_location("warm", {str(SCRIPT)!r})\n'
            'warm = importlib.util.module_from_spec(spec); spec.loader.exec_module(warm)\n'
            f'warm.runtime_dir = lambda: pathlib.Path({str(self.folder)!r})\n'
            'warm.find_flutter_root = lambda: warm.runtime_dir()\n'
            f'warm.prepare = {prepare}\n'
            f'warm.RECENTLY_USED = {recent}\n'
            f'sys.exit(warm.serve(pathlib.Path({str(root)!r})))\n')
        process = subprocess.Popen([sys.executable, '-c', code])
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        return root, process

    def wait_for(self, condition):
        deadline = time.monotonic() + 20
        while not condition():
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.02)

    def answers(self, root):
        return warm.ask(warm.socket_path(root), {'op': 'idle'}, 2) is not None

    def test_servers_that_start_together_keep_to_the_limit(self):
        started = [self.start(f'app{i}') for i in range(4)]
        self.wait_for(lambda: sum(process.poll() is not None for _, process in started) == 2)
        self.wait_for(lambda: sum(self.answers(root) for root, _ in started) == warm.MAX_SERVERS)

    def test_a_new_server_replaces_the_one_idle_for_longest(self):
        started = []
        for name in ('first', 'second', 'third'):
            started.append(self.start(name, recent=0))
            self.wait_for(lambda: self.answers(started[-1][0]))
        self.assertEqual(started[0][1].wait(10), 0)
        self.assertTrue(self.answers(started[1][0]))

    def test_stop_during_flutter_preparation_also_stops_its_child(self):
        fake = self.folder / 'flutter'
        # A bounded stand-in for a compiler that outlives its launcher.
        child = ("import pathlib,time\np=pathlib.Path('beat')\n"
                 "for i in range(100): p.write_text(str(i)); time.sleep(0.04)\n")
        fake.write_text(f'#!{sys.executable}\nimport subprocess,sys\n'
                        f'subprocess.run([sys.executable, "-c", {child!r}])\n')
        fake.chmod(0o700)
        with mock.patch.dict(os.environ, PATH=str(self.folder) + os.pathsep + os.environ['PATH']):
            root, process = self.start('active', 'warm.prepare')
        beat = root / 'beat'
        self.wait_for(lambda: beat.exists() and beat.read_text())
        warm.stop(root)
        self.assertEqual(process.wait(5), 0)
        last = beat.read_text()
        time.sleep(0.3)
        self.assertEqual(beat.read_text(), last)

    def test_stop_reaches_a_server_that_is_still_preparing(self):
        root, process = self.start('app', 'lambda root: time.sleep(60)')
        lock = warm.socket_path(root).with_suffix('.lock')
        self.wait_for(lambda: lock.exists() and lock.read_text())
        warm.stop(root)
        self.assertEqual(process.wait(10), 0)
        self.assertFalse(warm.starting(root))


class CommandsTest(unittest.TestCase):
    def test_reads_the_commands_of_a_verbose_run(self):
        compiler, tester = warm.parse_commands(
            '[  +1 ms] /sdk/dartaotruntime /sdk/frontend_server_aot.dart.snapshot --sdk-root /s '
            '--output-dill /tmp/o.dill\n'
            '[ ] test 0: Starting flutter_tester process with command=[/e/flutter_tester, --a, '
            '/tmp/listener.dill], environment={A: b}\n')
        self.assertEqual(compiler[-2:], ['--output-dill', '/tmp/o.dill'])
        self.assertEqual(tester, ['/e/flutter_tester', '--a'])

    def test_unknown_output_is_not_used(self):
        with self.assertRaises(warm.Unsupported):
            warm.parse_commands('something else')


if __name__ == '__main__':
    unittest.main()
