#!/usr/bin/env python3
"""Inspect the real daemon's outgoing glossary prompts using synthetic local pages."""
import json
from pathlib import Path
import tempfile

from fixtures import make_pages
from verify_runtime import Client, FAKE_WORKER, Server


def prompt(payload):
    message = payload['messages'][1]['content']
    if isinstance(message, list):
        message = next(part['text'] for part in message if part.get('text', '').startswith('{'))
    return json.loads(message.removesuffix('\n/no_think'))


def write_glossary(work, *terms):
    marker = work / '.koma-glossary.json'
    marker.write_text(json.dumps({'version': 1, 'entries': [
        {'source': ja, 'target': zh} for ja, zh in terms
    ]}, ensure_ascii=False), encoding='utf-8')


def check(root, folder, mode, provider):
    fixture = make_pages(folder / 'fixtures')[0]
    chapter = folder / 'work-A' / 'chapter-2'
    other = folder / 'work-B'
    chapter.mkdir(parents=True)
    other.mkdir()
    image = chapter / 'page.png'
    image.write_bytes(Path(fixture['image']).read_bytes())
    # Equal bytes intentionally share a Koma page cache. A targeted retry must
    # still select terms from the actual input path, even through its snapshot.
    alias = other / image.name
    alias.write_bytes(image.read_bytes())
    other_terms = [('スズミ', '乙作专名')]
    write_glossary(other, *other_terms)
    seed = folder / 'seed'
    cache_dir = seed / 'vision-v1' if mode == 'vision' else seed
    cache_dir.mkdir(parents=True)
    page = json.loads(Path(fixture['cache']).read_bytes())
    page['blocks'][0].update(source='スズミさんです', translation='', ocr_confirmed=True)
    page['blocks'][1].update(source='ハナコさんです', translation='人工保留', ocr_confirmed=True)
    page['blocks'].append(dict(page['blocks'][0], id='3', box=[160, 170, 195, 225],
                               source='おはよう'))
    page['blocks'].append(dict(page['blocks'][0], id='4', box=[30, 170, 65, 225],
                               source='スズミさんは行かない'))
    (cache_dir / Path(fixture['cache']).name).write_text(json.dumps(page), encoding='utf-8')

    worker = folder / 'core' / 'python' / 'model_worker.py'
    worker.parent.mkdir(parents=True)
    worker.write_text(FAKE_WORKER, encoding='utf-8')
    weights = folder / 'weights'
    weights.mkdir()
    with Server() as server:
        client = Client(root, folder / 'runtime', weights, worker, seed)
        try:
            def run(source=image, block=None, unit='blocks', model='same-model', expected_error=None):
                args = dict(operation='translate', mode=mode, model=model,
                            provider=provider, base_url=server.url, images=[str(source)],
                            batch_size=1, unit=unit)
                if block:
                    opened = client.call('load_page', image=str(source), mode=mode)
                    args.update(block_id=block, retry=True, cache=opened['cache'], revision=opened['revision'])
                server.calls.clear()
                result = client.call('process', **args)['pages'][0]
                if expected_error:
                    assert not result['ok'] and expected_error in result['error'], result
                else:
                    assert result['ok'] and result['result']['issues'] == 0, result
                return [call['payload'] for call in server.calls
                        if call['path'].endswith(('/chat/completions', '/api/chat'))]

            # No marker: keep the original request for a target whose neighbors will match.
            assert run()
            reviewed = client.call('proofread_page', image=str(image), mode=mode)
            item = next(issue for issue in reviewed['items'] if issue['block_id'] == '4')
            client.call('confirm_proofread_item', image=str(image), mode=mode, block_id='4',
                        signature=item['signature'], expected_revision=reviewed['revision'])
            baseline, = run(block='3')
            assert 'glossary' not in json.dumps(baseline)
            write_glossary(chapter.parent, ('スズミ', '铃美'), ('ハナコ', '花子'))
            assert not run(), 'writing terms invalidated an existing translation'
            assert run(block='3') == [baseline], 'an unrelated term changed the outgoing request'
            matched, = run(block='1')
            assert prompt(matched)['glossary'] == [{'source': 'スズミ', 'target': '铃美'}]
            assert 'glossary' in matched['messages'][0]['content']
            assert not run(), 'retry invalidated sibling translations'
            blocks = client.call('load_page', image=str(image), mode=mode)['page']['blocks']
            manual = next(b for b in blocks if b['id'] == '2')
            assert manual['edited'] and manual['translation'] == '人工保留'
            # A real request after changing an entry sees the new value immediately.
            write_glossary(chapter.parent, ('スズミ', '铃美同学'), ('ハナコ', '花子'))
            assert not run()
            updated, = run(block='1')
            assert prompt(updated)['glossary'] == [{'source': 'スズミ', 'target': '铃美同学'}]
            different, = run(alias, block='1')
            assert prompt(different)['glossary'] == [{'source': 'スズミ', 'target': '乙作专名'}]
            bulk = [prompt(p) for p in run(model='other-model')]
            assert {key for data in bulk for key in data['target_ids']} == {'1', '3'}
            for data in bulk:
                expected = [{'source': 'スズミ', 'target': '铃美同学'}] if '1' in data['target_ids'] else None
                assert data.get('glossary') == expected, data
            if mode == 'text':
                payloads = run(unit='dialogues')
                assert any(prompt(p)['target_ids'][0].startswith('d') and
                           prompt(p).get('glossary') == [{'source': 'スズミ', 'target': '铃美同学'}]
                           for p in payloads), [prompt(p) for p in payloads]

            # Only an explicitly registered complete identical pair may bypass
            # the ordinary echo check, and the receipt must survive reopening.
            current = client.call('load_page', image=str(image), mode=mode)
            client.call('edit', cache=current['cache'], block_id='1', revision=current['revision'],
                        values={'source': '守月'})
            server.translation = '守月'
            for unit in (['blocks', 'dialogues'] if mode == 'text' else ['blocks']):
                write_glossary(chapter.parent, ('守月', '守月'))
                assert run(unit=unit)
                write_glossary(chapter.parent, ('守月', '望月'))
                assert not run(unit=unit)
                opened = client.call('load_page', image=str(image), mode=mode)['page']
                accepted = next(b for b in opened['blocks'] if b['id'] == '1')
                assert accepted['glossary_verbatim'] == accepted['source'] == accepted['translation'] == '守月'
                assert not accepted['error'] and not accepted['quality_warnings'], accepted
                if unit == 'dialogues':
                    group = next(d for d in opened['dialogues'] if '1' in d['block_ids'])
                    assert group['translation_complete'] and group['translation_mode'] == 'dialogue', group
            server.mode = 'echo'
            run(block='3', expected_error='原样返回了日文')
            if mode == 'text':
                run(block='1', expected_error='原样返回了日文')
        finally:
            client.close()


if __name__ == '__main__':
    project = Path(__file__).resolve().parents[2]
    with tempfile.TemporaryDirectory(prefix='koma-glossary-check-') as tmp:
        for translation_mode, service in [('text', 'ollama'), ('text', 'omlx'), ('vision', 'omlx')]:
            check(project, Path(tmp) / f'{translation_mode}-{service}', translation_mode, service)
            print(f'{translation_mode}/{service} glossary requests and cache behavior passed', flush=True)
