import importlib.util
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'tools/herdr/dashboard/dashboard-open.py'


def load():
    spec = importlib.util.spec_from_file_location('dashboard_open', SCRIPT)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class DashboardOpenTests(unittest.TestCase):
    def setUp(self):
        self.module = load()
        self.spaces = []
        self.calls = []
        self.env = tempfile.TemporaryDirectory()
        self.addCleanup(self.env.cleanup)
        patch.dict(os.environ, {'HOME': self.env.name, 'XDG_DATA_HOME': '',
                                'XDG_STATE_HOME': str(Path(self.env.name, 'state'))}).start()
        patch.object(self.module, 'herdr', side_effect=self.herdr).start()
        patch.object(self.module.time, 'sleep').start()
        self.addCleanup(patch.stopall)

    def herdr(self, *args):
        self.calls.append(args)
        if args == ('workspace', 'list'):
            return {'workspaces': list(self.spaces)}
        if args[:2] == ('workspace', 'create'):
            return {'workspace': {'workspace_id': 'w1', 'label': 'Projects'},
                    'root_pane': {'workspace_id': 'w1', 'pane_id': 'w1:p1'},
                    'already_open': False}
        if args[:2] == ('pane', 'process-info'):
            return {'process_info': {'pane_id': 'w1:p1', 'shell_pid': 100,
                                    'foreground_processes': [{'pid': 100, 'name': 'zsh'}]}}
        return {}

    def test_creates_dashboard_in_its_primary_pane(self):
        with tempfile.TemporaryDirectory() as home, patch.dict(os.environ, {'HOME': home, 'XDG_DATA_HOME': ''}):
            installed = Path(home, '.local/share/dotfiles/herdr-dashboard')
            installed.mkdir(parents=True)
            (installed / 'dashboard.py').touch()
            with patch.object(self.module.fcntl, 'flock') as lock:
                self.module.open_dashboard()
        lock.assert_called_once()
        self.assertEqual(self.calls[-1], ('pane', 'run', 'w1:p1', './dashboard.py'))
        create = next(call for call in self.calls if call[:2] == ('workspace', 'create'))
        self.assertIn('DOTFILES_KEYRING_PROMPT=0', create)

    def test_focuses_existing_dashboard_without_sending(self):
        self.spaces.append({'workspace_id': 'w1', 'label': 'Projects'})
        self.module.open_dashboard()
        self.assertEqual(self.calls[-1], ('workspace', 'focus', 'w1'))
        self.assertFalse(any(call[:2] == ('pane', 'run') for call in self.calls))

    def test_duplicate_or_missing_install_fails(self):
        with tempfile.TemporaryDirectory() as home, patch.dict(os.environ, {'HOME': home, 'XDG_DATA_HOME': ''}):
            with self.assertRaisesRegex(ValueError, 'make herdr-dashboard'):
                self.module.open_dashboard()
            self.spaces.extend([{'workspace_id': 'w1', 'label': 'Projects'},
                                {'workspace_id': 'w2', 'label': 'Projects'}])
            with self.assertRaisesRegex(ValueError, 'duplicate'):
                self.module.open_dashboard()


if __name__ == '__main__':
    unittest.main()
