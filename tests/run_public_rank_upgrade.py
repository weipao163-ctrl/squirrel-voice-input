"""Exercise bundled macOS resources in separate librime processes with disposable data."""
import argparse
import ctypes
import multiprocessing
from pathlib import Path
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
from rime_api import Config, Rime
from run_real_rime import Harness
from run_public_pinyin_probe import PHRASES


def check(app, user, phase):
    contents = app / 'Contents'
    shared, runtime = contents / 'SharedSupport', contents / 'Frameworks'
    engine = Rime(runtime / 'librime.1.dylib', shared, user, [runtime / 'rime-plugins/librime-lua.dylib'])
    h = Harness(engine)

    def menu(code):
        h.steps.clear()
        engine.clear_composition(h.sid)
        h.type(code)
        _, opened = h.key('space')
        assert opened['phase'] == 'selecting' and not opened['commit'], code
        return opened['candidates']

    def pick(code, word):
        _, selected = h.key('asdfghjkl'[menu(code).index(word)])
        assert selected['commit'] == word

    try:
        # Mimic the full check on first install or migration. All later
        # processes use the same already deployed profile without rebuilding.
        if phase in ('seed', 'upgrade'):
            assert engine.start_maintenance(True)
            engine.join_maintenance_thread()
            config = Config()
            assert engine.schema_open(b'luna_pinyin', ctypes.byref(config))
            try:
                def get(key):
                    return engine.config_get_cstring(ctypes.byref(config), key)

                assert get(b'translator/user_dict') == b'luna_pinyin'
                assert get(b'test_keep/custom') == b'preserved'
                expected = None if phase == 'seed' else b'luna_pinyin_selection_rank'
                assert get(b'selection_rank/user_dict') == expected
            finally:
                engine.config_close(ctypes.byref(config))
        h.start('luna_pinyin')
        engine.set_option(h.sid, b'zh_hans', True)
        engine.set_option(h.sid, b'zh_hant', False)
        if phase == 'seed':
            for code, word, count in [('shi', '是', 35), ('nihao', '你好', 100),
                                      ('shi', '时', 24), ('nihao', '你好', 1)]:
                for _ in range(count):
                    pick(code, word)
            assert menu('shi')[:2] == ['时', '是']
        elif phase == 'upgrade':
            assert menu('shi')[:2] == ['时', '是']
            pick('shi', '是')
            assert menu('shi')[:2] == ['是', '时']
        elif phase == 'reopen':
            assert menu('shi')[:2] == ['是', '时']
            pick('shi', '时')
            assert menu('shi')[0] == '时'
        else:
            # With letter selection disabled, typo queries run on every
            # prefix. Repeating in fresh processes varies Lua GC timing.
            engine.set_option(h.sid, b'letter_selection_disabled', True)
            for code, _ in PHRASES:
                engine.clear_composition(h.sid)
                for ch in code:
                    assert engine.process_key(h.sid, ord(ch), 0), code
                state = engine.state(h.sid)
                assert state['candidates'] and not state['commit'] and not state['error'], code
    finally:
        if h.sid:
            engine.destroy_session(h.sid)
        engine.finalize()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--previous', required=True, type=Path, help='Unpacked 0.2.03 .app')
    parser.add_argument('--app', required=True, type=Path, help='Current .app')
    parser.add_argument('--rounds', type=int, default=20)
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error('--rounds must be positive')
    context = multiprocessing.get_context('spawn')
    with tempfile.TemporaryDirectory(prefix='public-rank-upgrade-') as temp:
        user = Path(temp)
        custom = user / 'luna_pinyin.custom.yaml'
        defaults = args.previous / 'Contents/SharedSupport/luna_pinyin.custom.yaml'
        fixture = defaults.read_bytes() + b'\n  test_keep/custom: preserved\n'
        custom.write_bytes(fixture)
        for phase in ['seed', 'upgrade', 'reopen'] + ['stress'] * args.rounds:
            app = args.previous if phase == 'seed' else args.app
            child = context.Process(target=check, args=(app.resolve(), user, phase))
            child.start()
            child.join(120)
            if child.is_alive():
                child.kill()
                child.join()
                raise TimeoutError(phase)
            assert child.exitcode == 0, (phase, child.exitcode)
            assert custom.read_bytes() == fixture
    print(f'PASS: existing history, custom patch, explicit choice, reopen, reversal, '
          f'{args.rounds} separate processes x {len(PHRASES)} opt-out inputs')


if __name__ == '__main__':
    main()
