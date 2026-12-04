import ast
from pathlib import Path
import unittest
from unittest.mock import Mock


def load_handler_methods():
    installer = Path(__file__).resolve().parents[1] / 'install-panel.sh'
    script = installer.read_text(encoding='utf-8')
    application = script.split('cat > "$APP_FILE" <<\'PY\'\n', 1)[1].split('\nPY\n', 1)[0]
    module = ast.parse(application, filename=str(installer))
    handler = next(node for node in module.body if isinstance(node, ast.ClassDef) and node.name == 'Handler')
    return {node.name: node for node in handler.body if isinstance(node, ast.FunctionDef)}


class PanelSessionBoundary(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.methods = load_handler_methods()
        gate = ast.Module(body=[cls.methods['require_panel_session']], type_ignores=[])
        cls.gate = compile(gate, '<panel session gate>', 'exec')

    def require_session(self, handler, path, prefix='/example-admin'):
        scope = {'PANEL_PATH': prefix}
        exec(self.gate, scope)
        return scope['require_panel_session'](handler, path)

    def test_outside_admin_namespace_gets_generic_not_found(self):
        for path, prefix in (('/unrelated', '/example-admin'),
                             ('/example-admin-other', '/example-admin'),
                             ('/', '')):
            with self.subTest(path=path, prefix=prefix):
                handler = Mock()
                self.assertFalse(self.require_session(handler, path, prefix))
                handler.send_data.assert_called_once_with('Not found', 404)
                handler.auth.assert_not_called()
                handler.redirect.assert_not_called()

    def test_admin_requires_a_session(self):
        handler = Mock()
        handler.auth.return_value = False
        self.assertFalse(self.require_session(handler, '/example-admin'))
        handler.redirect.assert_called_once_with('/login')
        handler.send_data.assert_not_called()

    def test_authenticated_admin_keeps_access(self):
        handler = Mock()
        handler.auth.return_value = True
        self.assertTrue(self.require_session(handler, '/example-admin/dashboard'))
        handler.redirect.assert_not_called()
        handler.send_data.assert_not_called()

    def test_both_handlers_require_the_boundary(self):
        for name in ('do_GET', 'do_POST'):
            with self.subTest(method=name):
                checks = [node for node in self.methods[name].body if isinstance(node, ast.If)
                          and ast.unparse(node.test) == 'not self.require_panel_session(path)']
                self.assertEqual(len(checks), 1)
                self.assertIsInstance(checks[0].body[0], ast.Return)
