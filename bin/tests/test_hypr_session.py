"""Run with python3 -m unittest discover -s bin/tests -v; no desktop required."""
import copy
import json
from pathlib import Path
import tempfile
import types
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / 'hypr-session.sh'
SOURCE = SCRIPT.read_text().split("<<'PY'\n", 1)[1].rsplit('\nPY', 1)[0]
mod = types.ModuleType('hypr_session')
exec(compile(SOURCE, str(SCRIPT), 'exec'), mod.__dict__)


def window(address, title='editor', ws=5, x=1000, y=0, width=1000, height=1000):
    return dict(address=address, savedAddress=address, initialClass='editor', title=title,
                workspace=dict(id=ws, name=str(ws)), floating=False, fullscreen=0,
                at=[x, y], size=[width, height], argv=['editor'], cwd='/tmp')


class SessionTests(unittest.TestCase):
    def test_check_reports_ambiguous_match_and_missing_executable_without_actions(self):
        reuse = window('old')
        missing = dict(window('missing'), initialClass='missing', argv=['/nonexistent/check-test'])
        state = dict(windows=[reuse, missing])
        responses = dict(monitors=[], clients=[window('first'), window('second')])
        with patch.object(mod, 'hypr_json', side_effect=responses.__getitem__), \
                patch.object(mod, 'dispatch') as dispatch, \
                patch.object(mod.subprocess, 'Popen') as launch, patch('builtins.print') as output:
            self.assertEqual(mod.check_session(state), 1)
            dispatch.assert_not_called()
            launch.assert_not_called()
        messages = "\n".join(call.args[0] for call in output.call_args_list)
        self.assertIn('2 equally ranked windows', messages)
        self.assertIn('executable unavailable: /nonexistent/check-test', messages)

    def test_doublecmd_restore_uses_shared_launcher_and_preserves_arguments(self):
        saved = dict(window('old'), initialClass='doublecmd',
                     argv=['env', 'QT_QPA_PLATFORM=xcb', '/usr/bin/doublecmd', '/tmp/two words'])
        self.assertEqual(mod.launch_argv(saved),
                         [str(Path.home() / 'bin/doublecmd-xcb'), '/tmp/two words'])

    def test_dwindle_pair_restores_order_and_size(self):
        left = window('old-left', ws=2, x=0, width=1872)
        right = window('old-right', ws=2, x=1880, width=672)
        monitor = dict(name='DP-2', width=2560, height=1440, scale=1, x=2560, y=0)
        workspace = dict(id=2, name='2', monitor='DP-2', layout='dwindle')
        state = dict(windows=[left, right], monitors=[monitor], workspaces=[workspace])
        # Current windows have the opposite order and a different split size.
        live = [window('right', ws=2, x=0), window('left', ws=2, x=1008)]
        vertical = [window('right', ws=2, x=0, y=0), window('left', ws=2, x=0, y=1008)]
        responses = dict(workspaces=[workspace], monitors=[monitor])
        reordered = [window('left', ws=2, x=0), window('right', ws=2, x=1008)]
        resized = [window('left', ws=2, x=0, width=1872), window('right', ws=2, x=1880, width=672)]
        with patch.object(mod, 'hypr_json', side_effect=responses.__getitem__), patch.object(mod, 'clients_now', side_effect=[vertical, live, reordered, resized]), patch.object(mod, 'dispatch', return_value=True) as dispatch:
            mod.restore_dwindle_pairs(state, [(left, 'left'), (right, 'right')])
            dispatch.assert_any_call('layout', 'togglesplit')
            dispatch.assert_any_call('swap', 'address:right')
            dispatch.assert_any_call('layout', 'splitratio 0.868526')
        # Extra tiled windows must prevent changing the split.
        with patch.object(mod, 'hypr_json', side_effect=responses.__getitem__), patch.object(mod, 'clients_now', return_value=live + [window('extra', ws=2)]), patch.object(mod, 'dispatch') as dispatch, patch.object(mod.time, 'monotonic', side_effect=[0, 10]):
            mod.restore_dwindle_pairs(state, [(left, 'left'), (right, 'right')])
            dispatch.assert_not_called()
        # Exact saved pixel geometry is unsafe after a display change.
        responses['monitors'] = [dict(monitor, scale=2)]
        with patch.object(mod, 'hypr_json', side_effect=responses.__getitem__), patch.object(mod, 'clients_now', return_value=live), patch.object(mod, 'dispatch') as dispatch:
            mod.restore_dwindle_pairs(state, [(left, 'left'), (right, 'right')])
            dispatch.assert_not_called()

    def test_dwindle_verifies_swap_before_resizing(self):
        left = window('old-left', ws=2, x=2564, y=52, width=1665, height=1384)
        right = window('old-right', ws=2, x=4237, y=52, width=879, height=1384)
        monitor = dict(name='DP-2', width=2560, height=1440, scale=1, x=2560, y=0)
        workspace = dict(id=2, name='2', monitor='DP-2', layout='dwindle')
        state = dict(windows=[left, right], monitors=[monitor], workspaces=[workspace])
        live = [window('right', ws=2, x=2564, y=52, height=1384),
                window('left', ws=2, x=3844, y=52, height=1384)]
        responses = dict(workspaces=[workspace], monitors=[monitor])
        with patch.object(mod, 'hypr_json', side_effect=responses.__getitem__), patch.object(mod, 'clients_now', return_value=live), patch.object(mod, 'dispatch', return_value=True) as dispatch, patch.object(mod.time, 'monotonic', side_effect=[0, 0, 2]), patch('sys.stderr') as errors:
            mod.restore_dwindle_pairs(state, [(left, 'left'), (right, 'right')])
            dispatch.assert_any_call('swap', 'address:right')
            self.assertFalse(any(call.args[0] == 'layout' and call.args[1].startswith('splitratio')
                                 for call in dispatch.call_args_list))
            errors.write.assert_any_call('Could not restore dwindle window order on workspace 2')

    def test_dwindle_waits_for_the_complete_window_set(self):
        left = window('left', ws=2, x=2564)
        right = window('right', ws=2, x=3844)
        with patch.object(mod, 'clients_now', side_effect=[[left], [left, right, window('startup', ws=2)], [left, right]]), patch.object(mod.time, 'sleep'):
            self.assertEqual(mod.wait_for_split('2', {'left', 'right'}, lambda pair: True), [left, right])

    def test_dwindle_recovers_a_replaced_or_misplaced_main_window(self):
        left = dict(window('old-left', ws=2), initialClass='discord')
        right = dict(window('old-right', ws=2), initialClass='org.mozilla.Thunderbird')
        actual_left = dict(window('live-left', ws=3), initialClass='discord')
        actual_right = dict(window('live-right', ws=2), initialClass='org.mozilla.Thunderbird')
        restored = [(left, 'startup-window'), (right, 'live-right')]
        with patch.object(mod, 'clients_now', return_value=[actual_left, actual_right]), patch.object(mod, 'dispatch', return_value=True) as dispatch:
            recovered = mod.recover_dwindle_members(dict(windows=[left, right]), [left, right], restored, '2')
            self.assertEqual(recovered, {'old-left': 'live-left', 'old-right': 'live-right'})
            dispatch.assert_any_call('movetoworkspace', 'address:live-left', '2')
            self.assertEqual(restored, [(left, 'live-left'), (right, 'live-right')])

    def test_later_launch_failure_does_not_skip_dwindle_restoration(self):
        left = dict(window('old-left', ws=2), initialClass='discord')
        right = dict(window('old-right', ws=2), initialClass='org.mozilla.Thunderbird')
        late = dict(window('old-late', ws=3), initialClass='steam')
        state = dict(version=2, windows=[left, right, late], workspaces=[])
        calls = []
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'session.json'
            path.write_text(json.dumps(state))
            with patch.object(mod, 'hypr_json', return_value=[]), patch.object(mod, 'restore_window', side_effect=['left', 'right', RuntimeError('failed')]), patch.object(mod, 'dispatch', side_effect=lambda *a: calls.append(a) or True), patch.object(mod, 'restore_master_layouts'), patch.object(mod, 'restore_dwindle_pairs', side_effect=lambda *a: calls.append(('dwindle',))):
                mod.restore_session(path)
        self.assertIn(('dwindle',), calls)
        self.assertLess(calls.index(('fullscreenstate', 'address:right', '0')), calls.index(('dwindle',)))

    def test_startup_command_and_directory_used_for_launch(self):
        saved = window('old')
        argv = ['terminal', '--title=two words', '-x', 'program', 'literal;argument']
        saved['startup'] = dict(argv=argv, cwd='/tmp', **{'class': 'CodexSession'})
        opened = dict(window('new', ws=2), initialClass='CodexSession')
        with patch.object(mod, 'clients_now', side_effect=[[], [], [opened]]), patch.object(mod, 'hypr_json', return_value=[]), patch.object(mod, 'dispatch', return_value=True), patch.object(mod.subprocess, 'Popen') as launch, patch.object(mod.time, 'sleep'):
            self.assertEqual(mod.restore_window(saved, set()), 'new')
            self.assertEqual(launch.call_args.args[0], argv)
            self.assertEqual(launch.call_args.kwargs['cwd'], '/tmp')
            self.assertNotIn('shell', launch.call_args.kwargs)

    def test_startup_survives_repeated_saves_with_new_address_and_title(self):
        old = window('old', title='original')
        old['startup'] = dict(argv=['terminal', '-x', 'codex', 'resume'], **{'class': 'CodexSession'})
        live = dict(window('new', title='changing title'), initialClass='CodexSession')
        responses = dict(clients=[live], workspaces=[], monitors=[], activeworkspace={}, activewindow={})
        with tempfile.TemporaryDirectory() as directory, patch.object(mod, 'hypr_json', side_effect=responses.__getitem__), patch.object(mod, 'process_info', return_value=dict(argv=['captured'], cwd='/tmp')):
            path = Path(directory) / 'session.json'
            path.write_text(json.dumps(dict(version=2, windows=[old])))
            for address in ('new', 'newer'):
                live['address'] = address
                live['title'] += ' changed'
                mod.save_session(path)
                saved = json.loads(path.read_text())['windows']
                self.assertEqual(len(saved), 1)
                self.assertEqual(saved[0]['startup'], old['startup'])
                self.assertEqual(saved[0]['savedAddress'], address)

    def test_startup_preserved_for_current_window_despite_changed_title(self):
        old = window('same', title='before')
        old['startup'] = dict(argv=['terminal'])
        live = window('same', title='after')
        mod.preserve_startups([old], [live])
        self.assertEqual(live['startup'], old['startup'])

    def test_ambiguous_startup_is_retained_not_attached_to_arbitrary_window(self):
        old = window('old')
        old['startup'] = dict(argv=['terminal'])
        windows = [window('a'), window('b')]
        mod.preserve_startups([old], windows)
        self.assertNotIn('startup', windows[0])
        self.assertNotIn('startup', windows[1])
        self.assertEqual(windows[2], old)

    def test_startup_existing_window_is_reused_without_launch(self):
        saved = dict(window('live'), pid=123, startup=dict(argv=['terminal'], **{'class':'CodexSession'}))
        live = dict(window('live', title='changed'), pid=123)
        with patch.object(mod, 'clients_now', return_value=[live]), patch.object(mod, 'dispatch', return_value=True), patch.object(mod.subprocess, 'Popen') as launch:
            self.assertEqual(mod.restore_window(saved, set()), 'live')
            launch.assert_not_called()

    def test_invalid_startup_does_not_overwrite_saved_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'session.json'
            content = json.dumps(dict(windows=[dict(startup=dict(argv='not an array'))]))
            path.write_text(content)
            with self.assertRaises(RuntimeError):
                mod.save_session(path)
            self.assertEqual(path.read_text(), content)

    def test_startup_unique_class_reuses_changed_title_on_wrong_workspace(self):
        saved = dict(window('old'), startup=dict(argv=['terminal'], **{'class':'CodexSession'}))
        live = dict(window('new', title='different', ws=2), initialClass='CodexSession')
        with patch.object(mod, 'clients_now', return_value=[live]):
            self.assertEqual(mod.match_existing(saved, set()), live)

    def test_steam_waits_past_old_timeout_and_ignores_startup_window(self):
        saved = window('old', title='Steam')
        saved['initialClass'] = 'steam'
        splash = window('splash', title='Updating Steam', ws=5)
        splash['initialClass'] = 'steam'
        opened = window('main', title='Steam', ws=2)
        opened['initialClass'] = 'steam'
        clock = [0]

        def sleep(seconds):
            clock[0] += seconds

        def clients():
            return [opened] if clock[0] >= 90 else [splash]

        with patch.object(mod, 'clients_now', side_effect=clients), patch.object(mod, 'hypr_json', return_value=[]), patch.object(mod, 'dispatch', return_value=True) as dispatch, patch.object(mod.subprocess, 'Popen') as launch, patch.object(mod.time, 'sleep', side_effect=sleep), patch.object(mod.time, 'monotonic', side_effect=lambda: clock[0]):
            launch.return_value.poll.return_value = 0
            self.assertEqual(mod.restore_window(saved, set()), 'main')
            self.assertGreaterEqual(clock[0], 90)
            dispatch.assert_any_call('movetoworkspace', 'address:main', '5')

    def test_steam_accepts_existing_window_retargeted_by_launcher(self):
        saved = window('old', title='Steam')
        saved['initialClass'] = 'steam'
        startup = window('reused', title='Updating Steam', ws=2)
        startup['initialClass'] = 'steam'
        opened = dict(startup, title='Steam')
        with patch.object(mod, 'clients_now', side_effect=[[startup], [startup], [opened]]), patch.object(mod, 'hypr_json', return_value=[]), patch.object(mod, 'dispatch', return_value=True), patch.object(mod.subprocess, 'Popen'), patch.object(mod.time, 'sleep'):
            self.assertEqual(mod.restore_window(saved, set()), 'reused')

    def test_steam_matches_main_window_after_its_title_changes(self):
        saved = dict(window('old', title='Steam', ws=3), initialClass='steam')
        main = dict(window('main', title='Library', ws=5),
                    initialClass='Steam', initialTitle='Steam')
        splash = dict(window('splash', title='Updating Steam', ws=5),
                      initialClass='steam', initialTitle='Updating Steam')
        self.assertTrue(mod.window_matches(saved, main))
        self.assertFalse(mod.window_matches(saved, splash))

    def test_steam_helper_snapshot_launches_main_client(self):
        saved = window('old')
        saved.update(initialClass='steam', argv=['./steamwebhelper', '-steampid=3567'])
        opened = window('new', ws=3)
        opened['initialClass'] = 'steam'
        with patch.object(mod, 'clients_now', side_effect=[[], [], [opened]]), patch.object(mod, 'hypr_json', return_value=[]), patch.object(mod, 'dispatch', return_value=True), patch.object(mod.subprocess, 'Popen') as launch, patch.object(mod.time, 'sleep'):
            self.assertEqual(mod.restore_window(saved, set()), 'new')
            self.assertEqual(launch.call_args.args[0], ['steam', 'steam://open/main'])

    def test_other_apps_keep_saved_command(self):
        saved = window('old')
        self.assertEqual(mod.launch_argv(saved), ['editor'])

    def test_discord_versioned_snapshot_uses_stable_launcher(self):
        saved = window('old')
        saved.update(initialClass='discord', argv=['/missing/app-1.0.168/Discord'])
        self.assertEqual(mod.launch_argv(saved), ['discord'])
        saved['startup'] = dict(argv=['custom-discord', '--flag'])
        self.assertEqual(mod.launch_argv(saved), ['custom-discord', '--flag'])

    def test_duplicate_matching_claims_distinct_windows(self):
        saved = window('old')
        with patch.object(mod, 'clients_now', return_value=[window('a'), window('b')]):
            self.assertEqual(mod.match_existing(saved, {'a'})['address'], 'b')
            self.assertIsNone(mod.match_existing(saved, {'a', 'b'}))

    def test_exact_title_matches_even_on_wrong_workspace(self):
        with patch.object(mod, 'clients_now', return_value=[window('a', ws=2), window('b', title='other')]):
            self.assertEqual(mod.match_existing(window('old'), set())['address'], 'a')

    def test_unique_saved_window_is_reused_after_title_and_workspace_change(self):
        saved = dict(window('old', title='previous', ws=2), initialClass='discord')
        live = dict(window('new', title='current', ws=5), initialClass='discord')
        with patch.object(mod, 'clients_now', return_value=[live]), patch.object(mod, 'dispatch', return_value=True) as dispatch, patch.object(mod.subprocess, 'Popen') as launch:
            self.assertIsNone(mod.match_existing(saved, set()))
            self.assertEqual(mod.restore_window(saved, set(), unique_class=True), 'new')
            launch.assert_not_called()
            dispatch.assert_any_call('movetoworkspace', 'address:new', '2')

    def test_explicit_workspace_and_floating_geometry(self):
        saved = window('old'); saved['floating'] = True
        calls = []
        with patch.object(mod, 'dispatch', side_effect=lambda *args: calls.append(args) or True):
            claimed = set()
            self.assertEqual(mod.place_window(saved, window('new', ws=2), claimed), 'new')
        self.assertEqual(calls[0], ('movetoworkspace', 'address:new', '5'))
        self.assertIn(('resize', 'address:new 1000 1000'), calls)
        self.assertEqual(claimed, {'new'})

    def test_failed_move_does_not_report_success(self):
        with patch.object(mod, 'dispatch', return_value=False):
            with self.assertRaises(RuntimeError):
                mod.place_window(window('old'), window('new'), set())

    def test_save_records_master_order_and_monitor_name(self):
        clients = [window('master'), window('bottom', x=0, y=500, height=500),
                   window('top', x=0, height=500)]
        for c in clients:
            c['monitor'] = 0
        responses = dict(clients=clients, workspaces=[dict(id=5, name='5', monitor='DP-1', tiledLayout='master')],
                         monitors=[dict(id=0, name='DP-1')], activeworkspace=dict(id=5, name='5'), activewindow={})
        with tempfile.TemporaryDirectory() as directory, patch.object(mod, 'hypr_json', side_effect=responses.__getitem__), patch.object(mod, 'option', return_value='right'):
            target = Path(directory) / 'state.json'
            mod.save_session(target)
            state = json.loads(target.read_text())
            self.assertEqual(state['workspaces'][0]['masterPlacement']['order'], ['master', 'top', 'bottom'])
            self.assertEqual(state['windows'][0]['workspace']['monitor'], 'DP-1')
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)

    def test_master_order_swaps_by_address(self):
        live = [window('a'), window('b', x=0, height=500), window('c', x=0, y=500, height=500)]
        saved = [window('old-a'), window('old-b'), window('old-c')]
        state = dict(workspaces=[dict(id=5, name='5', masterPlacement=dict(
            order=['old-c', 'old-b', 'old-a'], orientation='right', ratio=.6))])
        focused = [None]
        calls = []
        def dispatch(name, parameter='', extra=''):
            calls.append((name, parameter))
            if name == 'focuswindow':
                focused[0] = parameter.removeprefix('address:')
            if name == 'swap':
                a = next(c for c in live if c['address'] == focused[0])
                b = next(c for c in live if c['address'] == parameter.removeprefix('address:'))
                a['at'], b['at'] = b['at'], a['at']
            return True
        with patch.object(mod, 'hypr_json', return_value=[dict(id=5, name='5', tiledLayout='master')]), patch.object(mod, 'clients_now', side_effect=lambda: copy.deepcopy(live)), patch.object(mod, 'dispatch', side_effect=dispatch):
            mod.restore_master_layouts(state, list(zip(saved, ['a', 'b', 'c'])))
        self.assertEqual(next(c for c in live if c['address'] == 'c')['at'], [1000, 0])
        self.assertIn(('layout', 'mfact exact 0.60000'), calls)

    def test_dispatch_uses_lua_window_address(self):
        result = types.SimpleNamespace(returncode=0, stdout='ok', stderr='')
        with patch.object(mod, 'run_hyprctl', return_value=result) as run:
            self.assertTrue(mod.dispatch('movetoworkspace', 'address:0xabc', 'name:work'))
        self.assertEqual(run.call_args.args, ('dispatch',
            'hl.dsp.window.move({ window = "address:0xabc", workspace = "name:work", follow = false })'))

    def test_dispatch_rejects_error_response_even_with_zero_exit_status(self):
        result = types.SimpleNamespace(returncode=0, stdout='invalid dispatcher', stderr='')
        with patch.object(mod, 'run_hyprctl', return_value=result):
            self.assertFalse(mod.dispatch('layout', 'splitratio 0.3'))

    def test_full_restore_reuses_each_window_once(self):
        saved = [window('old-a', title='first'), window('old-b', title='second')]
        live = [window('a', title='first', ws=2), window('b', title='second', ws=3)]
        state = dict(version=2, windows=saved, workspaces=[], activeWorkspace=dict(id=5, name='5'))
        with tempfile.TemporaryDirectory() as directory, patch.object(mod, 'hypr_json', return_value=[]), patch.object(mod, 'clients_now', return_value=live), patch.object(mod, 'dispatch', return_value=True) as dispatch, patch.object(mod.subprocess, 'Popen') as launch:
            target = Path(directory) / 'state.json'
            target.write_text(json.dumps(state))
            mod.restore_session(target)
            launch.assert_not_called()
            dispatch.assert_any_call('movetoworkspace', 'address:a', '5')
            dispatch.assert_any_call('movetoworkspace', 'address:b', '5')

    def test_delayed_new_window_on_wrong_workspace_gets_placed(self):
        saved = window('old')
        snapshots = iter([[], [], [], [window('new', ws=2)]])
        with patch.object(mod, 'clients_now', side_effect=lambda: next(snapshots)), patch.object(mod, 'hypr_json', return_value=[]), patch.object(mod, 'dispatch', return_value=True) as dispatch, patch.object(mod.subprocess, 'Popen') as launch, patch.object(mod.time, 'sleep'):
            launch.return_value.poll.return_value = None
            self.assertEqual(mod.restore_window(saved, set()), 'new')
            dispatch.assert_any_call('movetoworkspace', 'address:new', '5')


if __name__ == '__main__':
    unittest.main()
