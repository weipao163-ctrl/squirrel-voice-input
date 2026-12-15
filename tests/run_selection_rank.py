#!/usr/bin/env python3
"""Run full-pinyin and quick-table ranking checks with real librime and disposable dictionaries."""
import argparse
from pathlib import Path
import shutil
import tempfile
from textwrap import dedent

from rime_api import Rime
from run_real_rime import Harness, fixture_files, install

ROOT = Path(__file__).resolve().parents[1]
KEYS = 'asdfghjkl'
WORDS = '机构 结果 价格 几个 结构 机关 加工 经过 就给 间隔 进攻'.split()


def setup(shared, user):
    fixture_files(shared)
    user.mkdir()
    (shared / 'quick_fixture.dict.yaml').write_text(
        '---\nname: quick_fixture\nversion: "1"\nsort: by_weight\nuse_preset_vocabulary: false\n...\n'
        + ''.join(f'{word}\tjg\t{1000-i*10}\n' for i, word in enumerate(WORDS))
        + '健脾\tjianp\t900\n键盘\tjianpan\t800\n简评\tjianping\t700\n'
          '的\td\t1000\n到\td\t900\n地\td\t800\n')
    (user / 'quick_fixture.schema.yaml').write_text(
        'schema: {schema_id: quick_fixture, name: Quick, version: "1"}\n'
        'translator: {dictionary: quick_fixture, enable_user_dict: false}\n')
    recipe = (ROOT / 'config/rime_ice_selection_rank.patch.yaml').read_text()
    config = dedent(recipe[recipe.index('  selection_rank:'):]).replace('rime_ice', 'letter_fixture')
    typo = (ROOT / 'config/rime_ice_typo.patch.yaml').read_text()
    config += dedent(typo[typo.index('  typo_reference:'):]).replace('rime_ice', 'letter_fixture')
    with (shared / 'letter_fixture.dict.yaml').open('a') as dictionary:
        dictionary.write('时\tshi\t9500\n经\tjing\t1000\n场\tchang\t1000\n仓\tcang\t1000\n'
                         '经常\tjing chang\t100000\n京仓\tjing cang\t1\n')
    schema = shared / 'letter_fixture.schema.yaml'
    (user / schema.name).write_text(schema.read_text().replace(
        'punct_translator, script_translator', 'punct_translator, table_translator@quick_words, script_translator'
    ).replace('filters: [uniquifier]',
              'filters: ["lua_filter@*pinyin_typo_filter", "lua_filter@*selection_rank", uniquifier]') + """
pin_cand_filter: ["d\\t的"]
quick_words:
  dictionary: quick_fixture
  enable_user_dict: false
  enable_sentence: false
  enable_completion: true
  initial_quality: 1.25
""" + config)
    install(user, 'letter_fixture', True, keys=KEYS)
    shutil.copy2(ROOT / 'lua/selection_rank.lua', user / 'lua')
    shutil.copy2(ROOT / 'lua/pinyin_typo_filter.lua', user / 'lua')


def check(engine, reopen):
    h = Harness(engine)
    h.start()

    def menu(code):
        engine.clear_composition(h.sid)
        h.type(code)
        _, state = h.key('space')
        assert state['phase'] == 'selecting', state
        return state['candidates']

    def pick(items, word, mouse=False):
        i = items.index(word)
        if mouse:
            assert engine.select_candidate_on_current_page(h.sid, i)
            state = h.state()
        else:
            _, state = h.key(KEYS[i])
        assert state['commit'] == word and not state['input'], state
        assert not engine.property(h.sid, '_selection_rank_error')
        assert not engine.property(h.sid, '_letter_selection_learning_error')

    try:
        if reopen:
            assert menu('shi')[:2] == ['是', '时']
            pick(menu('shi'), '时', mouse=True)
            assert menu('shi')[:2] == ['时', '是']
            pick(menu('shi'), '是')
            assert menu('shi')[:2] == ['是', '时']
            assert menu('jg')[:3] == ['间隔', '结果', '价格']
            assert menu('jianp')[:2] == ['键盘', '健脾']
            assert menu('d') == ['的', '地', '到']
            assert menu('ni')[0] == '尼'
            assert menu('jingcang')[0] == '经常'
            pick(menu('jingcang'), '京仓')
            assert menu('jingcang')[0] == '京仓'
            assert menu('jingchang')[0] == '经常'
            pick(menu('jg'), '机构')
            assert menu('jg')[0] == '机构'
            return

        # More lifetime uses of 是, but a recent burst of 时 keeps it ahead
        # even after a native +1. Build this history without any rank records.
        engine.set_option(h.sid, b'durable_learning_disabled', 1)
        for code, word, repetitions in [('shi', '是', 35), ('nihao', '你好', 100),
                                        ('shi', '时', 24), ('nihao', '你好', 1)]:
            for _ in range(repetitions):
                pick(menu(code), word)
        engine.set_option(h.sid, b'durable_learning_disabled', 0)
        assert menu('shi')[:2] == ['时', '是']
        pick(menu('shi'), '是')
        assert menu('shi')[:2] == ['是', '时']
        engine.set_option(h.sid, b'durable_learning_disabled', 1)
        assert menu('shi')[:2] == ['时', '是']
        engine.set_option(h.sid, b'durable_learning_disabled', 0)
        assert menu('shi')[:2] == ['是', '时']
        h.key('Down')
        h.key('Escape')
        assert menu('shi')[:2] == ['是', '时']

        assert menu('jg') == WORDS[:9]
        h.key('Down')
        h.key('Escape')
        assert menu('jg') == WORDS[:9]
        for option in (b'incognito_mode', b'disable_user_dict', b'durable_learning_disabled'):
            engine.set_option(h.sid, option, 1)
            pick(menu('jg'), '价格')
            engine.set_option(h.sid, option, 0)
            assert menu('jg') == WORDS[:9]
        pick(menu('jg'), '价格')
        assert menu('jg') == ['价格', *WORDS[:2], *WORDS[3:9]]
        engine.set_option(h.sid, b'incognito_mode', 1)
        assert menu('jg') == WORDS[:9]
        engine.set_option(h.sid, b'incognito_mode', 0)
        pick(menu('jg'), '结果', mouse=True)
        assert menu('jg')[:3] == ['结果', '价格', '机构']
        _, second = h.key('Page_Down')
        assert second['candidates'] == WORDS[9:], second
        pick(second['candidates'], '间隔')
        assert menu('jg')[:3] == ['间隔', '结果', '价格']
        assert menu('jianp')[0] == '健脾'
        prefix = menu('jian')
        pick(menu('jianp'), '键盘')
        assert menu('jianp')[:2] == ['键盘', '健脾']
        assert menu('jian') == prefix
        pick(menu('d'), '地')
        assert menu('d') == ['的', '地', '到']
        pick(menu('ni'), '尼')
        assert menu('ni')[0] == '尼'
        assert menu('jingcang')[0] == '京仓'
        pick(menu('jingcang'), '经常')
        assert menu('jingcang')[0] == '经常'
        assert not engine.property(h.sid, '_selection_rank_error')
    finally:
        engine.destroy_session(h.sid)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--library', required=True, type=Path)
    parser.add_argument('--plugin', required=True, type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='selection-rank-') as temp:
        shared, user = Path(temp) / 'shared', Path(temp) / 'user'
        setup(shared, user)
        for reopen in (False, True):
            engine = Rime(args.library, shared, user, [args.plugin])
            try:
                if not reopen:
                    assert engine.deploy_config_file(b'default.yaml', b'config_version')
                    for schema in ('quick_fixture', 'letter_fixture'):
                        assert engine.deploy_schema(bytes(user / f'{schema}.schema.yaml'))
                check(engine, reopen)
            finally:
                engine.finalize()
    print('PASS: full-pinyin recency conflict, reversal, quick choices, completion, corrections, exact input, pins, paging, mouse, privacy and reopen')


if __name__ == '__main__':
    main()
