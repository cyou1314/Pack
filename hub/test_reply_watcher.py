import ast, asyncio, base64, binascii, json, re, unittest
from pathlib import Path
source = Path(__file__).with_name('room_watch.py').read_text(encoding='utf-8')
tree = ast.parse(source)
names = {'strip_reply_metadata', 'resolve_mention', 'parse_template_command', '_room_cursor_key', '_permanent_reason', '_template_failure_reason', '_handle_message'}
nodes = [n for n in tree.body if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)) and n.name in names or isinstance(n, ast.Assign) and any(isinstance(x, ast.Name) and x.id == '_REPLY_SUFFIX' for x in n.targets)]
ns = {'re': re, 'json': json, 'base64': base64, 'binascii': binascii}
exec(compile(ast.Module(body=nodes, type_ignores=[]), '<watcher>', 'exec'), ns)
async def post_stub(client, room, body, tag):
    client.posts.append((room, body, tag))
ns.update({'parse': lambda value: value, '_post_best_effort': post_stub,
            'log': lambda message: None})
def wire(body, author='成员🦊', text='旧话 @other'):
    encoded = base64.urlsafe_b64encode(json.dumps({'author': author, 'text': text}, ensure_ascii=False).encode()).decode().rstrip('=')
    return body + '\n\n[pack-reply-v1:' + encoded + ']'
class ReplyTests(unittest.TestCase):
    def test_plain_unchanged(self):
        for value in ('普通消息', '@absent 查一下', '正文\n\n[pack-reply-v1:bad]'):
            self.assertEqual(ns['strip_reply_metadata'](value), value)
    def test_snapshot_and_mention(self):
        body = ns['strip_reply_metadata'](wire('@absent 查一下'))
        self.assertEqual(body, '@absent 查一下')
        self.assertEqual(ns['resolve_mention'](body, ['absent','other'])[:2], ('hit','absent'))
        span = ns['resolve_mention'](body, ['absent','other'])[2]
        cleaned = re.sub(r'\s+', ' ', (body[:span[0]] + body[span[1]:]).strip())
        self.assertEqual(cleaned[:40], '查一下')
    def test_snapshot_mention_does_not_dispatch(self):
        self.assertEqual(ns['resolve_mention'](ns['strip_reply_metadata'](wire('普通回复')), ['absent','other'])[0], 'none')
    def test_template_args_clean(self):
        body = ns['strip_reply_metadata'](wire('模板：例子 参数'))
        self.assertEqual(ns['parse_template_command'](body, ['例子']), ('hit','例子','参数'))
    def test_template_name_with_spaces(self):
        parse = ns['parse_template_command']
        self.assertEqual(parse('模板:双语新闻汇总', ['双语新闻汇总']), ('hit','双语新闻汇总',''))
        self.assertEqual(parse('模板:双语新闻汇总 关键词', ['双语新闻汇总']), ('hit','双语新闻汇总','关键词'))
        self.assertEqual(parse('模板:Daily Digest today', ['Daily Digest']), ('hit','Daily Digest','today'))
    def test_room_cursor_is_stable_across_rename(self):
        cursors = {'id:42': 17}
        key, is_new, migrated = ns['_room_cursor_key'](cursors, {
            'id': 42, 'name': 'renamed room', 'last_message_id': 29})
        self.assertEqual((key, is_new, migrated), ('id:42', False, False))
        self.assertEqual(cursors[key], 17)
    def test_room_cursor_migrates_legacy_name(self):
        cursors = {'old room': 17}
        key, is_new, migrated = ns['_room_cursor_key'](cursors, {
            'id': 42, 'name': 'old room', 'last_message_id': 29})
        self.assertEqual((key, is_new, migrated), ('id:42', False, True))
        self.assertEqual(cursors, {'id:42': 17})
    def test_room_cursor_migrates_name_after_rename(self):
        cursors = {'old room': 17}
        room = {'id': 42, 'name': 'renamed room',
                'previous_names': ['old room'], 'last_message_id': 29}
        key, is_new, migrated = ns['_room_cursor_key'](cursors, room, [room])
        self.assertEqual((key, is_new, migrated), ('id:42', False, True))
        self.assertEqual(cursors, {'id:42': 17})
    def test_room_cursor_does_not_guess_reused_legacy_name(self):
        cursors = {'old room': 17}
        renamed = {'id': 42, 'name': 'renamed room',
                   'previous_names': ['old room'], 'last_message_id': 29}
        reused = {'id': 43, 'name': 'old room',
                  'previous_names': [], 'last_message_id': 35}
        key, is_new, migrated = ns['_room_cursor_key'](
            cursors, renamed, [renamed, reused])
        self.assertEqual((key, is_new, migrated), ('id:42', True, True))
        self.assertEqual(cursors['id:42'], 29)
        self.assertEqual(cursors['old room'], 17)
    def test_room_cursor_new_room_starts_at_latest(self):
        cursors = {}
        key, is_new, migrated = ns['_room_cursor_key'](cursors, {
            'id': 42, 'name': 'new room', 'last_message_id': 29})
        self.assertEqual((key, is_new, migrated), ('id:42', True, True))
        self.assertEqual(cursors[key], 29)
    def test_bad_json_fields_preserved(self):
        token = base64.urlsafe_b64encode(b'{"author":"","text":"x"}').decode().rstrip('=')
        value = '文字\n\n[pack-reply-v1:' + token + ']'
        self.assertEqual(ns['strip_reply_metadata'](value), value)
    def test_only_footer_stripped(self):
        value = wire('文本') + ' 后续正文'
        self.assertEqual(ns['strip_reply_metadata'](value), value)
    def test_template_transient_failure_bubbles_for_retry(self):
        class ClientStub:
            posts = []
            async def call_tool(self, name, args):
                raise RuntimeError('temporary transport failure')
        client = ClientStub()
        with self.assertRaisesRegex(RuntimeError, 'temporary transport failure'):
            asyncio.run(ns['_handle_message'](
                client, 'room', {'id': 7, 'body': '模板:daily'}, [], ['daily']))
        self.assertEqual(client.posts, [])
    def test_template_input_failure_is_reported_and_consumed(self):
        class ClientStub:
            posts = []
            async def call_tool(self, name, args):
                raise RuntimeError("template 'daily' requires an arg")
        client = ClientStub()
        result = asyncio.run(ns['_handle_message'](
            client, 'room', {'id': 8, 'body': '模板:daily'}, [], ['daily']))
        self.assertIsNone(result)
        self.assertEqual(len(client.posts), 1)
        self.assertIn('需要参数', client.posts[0][1])
if __name__ == '__main__': unittest.main(verbosity=2)
