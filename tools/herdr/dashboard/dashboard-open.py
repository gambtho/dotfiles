#!/usr/bin/env python3
"""Focus Projects, or open the installed dashboard in its primary pane."""
import fcntl
import json
import os
import subprocess
import sys
import time
from pathlib import Path


def herdr(*args):
    operation = ' '.join(args[:2])
    try:
        completed = subprocess.run(['herdr', *args], capture_output=True, text=True,
                                   timeout=10, check=True)
    except subprocess.CalledProcessError as error:
        raise ValueError(f'herdr {operation} failed: {error.stderr.strip() or error.returncode}') from error
    except subprocess.TimeoutExpired as error:
        raise ValueError(f'herdr {operation} timed out; inspect without resending') from error
    if not completed.stdout.strip() and args[:2] in (('pane', 'run'), ('workspace', 'focus')):
        return {}
    return json.loads(completed.stdout)['result']


def unique(spaces, label):
    matches = [workspace for workspace in spaces if workspace['label'] == label]
    if len(matches) > 1:
        raise ValueError(f'duplicate workspace label: {label}; inspect without sending input')
    return matches[0] if matches else None


def fresh_pane(result, spaces, label):
    workspace, pane = result['workspace'], result['root_pane']
    workspace_id = workspace['workspace_id']
    if (result.get('already_open', False) is not False
            or workspace_id in {item['workspace_id'] for item in spaces}
            or workspace['label'] != label or pane['workspace_id'] != workspace_id
            or not pane.get('pane_id')):
        raise ValueError(f'workspace {workspace_id}, pane {pane.get("pane_id")}: '
                         'already open/adopted or identity changed; sent nothing')
    return pane['pane_id']


def wait_shell(pane):
    for _ in range(30):
        info = herdr('pane', 'process-info', '--pane', pane)['process_info']
        foreground = info.get('foreground_processes') or []
        if (info.get('pane_id') == pane and len(foreground) == 1
                and foreground[0].get('pid') == info.get('shell_pid')
                and foreground[0].get('name', '').lstrip('-') in ('sh', 'bash', 'zsh', 'dash', 'fish')):
            return
        time.sleep(.1)
    raise ValueError(f'{pane}: shell is not alone in the foreground; sent nothing')


def open_dashboard():
    state_home = Path(os.environ.get('XDG_STATE_HOME') or Path.home() / '.local/state')
    state_home = state_home / 'dotfiles'
    state_home.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (state_home / 'herdr-dashboard-open.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        _open_dashboard_locked()


def _open_dashboard_locked():
    spaces = herdr('workspace', 'list')['workspaces']
    existing = unique(spaces, 'Projects')
    if existing:
        herdr('workspace', 'focus', existing['workspace_id'])
        return
    data = Path(os.environ.get('XDG_DATA_HOME') or Path.home() / '.local/share')
    dashboard = data / 'dotfiles/herdr-dashboard'
    if not (dashboard / 'dashboard.py').is_file():
        raise ValueError('dashboard is not installed; run make herdr-dashboard')
    result = herdr('workspace', 'create', '--cwd', str(dashboard), '--label', 'Projects',
                   '--focus', '--env', 'DOTFILES_KEYRING_PROMPT=0')
    pane = fresh_pane(result, spaces, 'Projects')
    wait_shell(pane)
    herdr('pane', 'run', pane, './dashboard.py')


def main():
    try:
        open_dashboard()
    except (ValueError, KeyError, TypeError, AttributeError, OSError,
            subprocess.SubprocessError) as error:
        print(f'Projects: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
