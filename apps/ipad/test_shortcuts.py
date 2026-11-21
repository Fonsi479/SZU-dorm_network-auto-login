"""Offline packaging checks: no Shortcuts execution, credential reads or network."""
import plistlib
import unittest
from unittest.mock import patch
from pathlib import Path
import subprocess
import tempfile
import build_shortcuts as build


class ShortcutPackagingTests(unittest.TestCase):
    def test_failed_signing_keeps_existing_artifacts(self):
        with tempfile.TemporaryDirectory() as temporary:
            destination = Path(temporary)
            existing = {}
            for setup, diagnostic in ((True, False), (False, False), (False, True)):
                name, _ = build.workflow(setup, diagnostic)
                path = destination / (name + '.shortcut')
                path.write_bytes(b'previous signed artifact')
                existing[path] = path.read_bytes()
            calls = 0

            def sign(command, **kwargs):
                nonlocal calls
                calls += 1
                if calls == 2:
                    raise subprocess.CalledProcessError(1, command)
                Path(command[command.index('--output') + 1]).write_bytes(b'new artifact')

            with patch('sys.argv', ['build_shortcuts.py', '--output', str(destination)]), \
                    patch.object(build.subprocess, 'run', side_effect=sign):
                with self.assertRaises(subprocess.CalledProcessError):
                    build.main()
            self.assertEqual(calls, 2)
            for path, content in existing.items():
                self.assertEqual(path.read_bytes(), content)

    def test_embedded_script_is_current_and_setup_opens_app(self):
        for setup in (True, False):
            _, workflow = build.workflow(setup)
            decoded = plistlib.loads(plistlib.dumps(workflow))
            params = decoded['WFWorkflowActions'][-1]['WFWorkflowActionParameters']
            source = (build.ROOT / 'SZU-Dorm.js').read_text()
            self.assertEqual(params['script'], source.split('// Node imports only the pure protocol functions;', 1)[0]
                             + 'return await SZUDorm.main(true);\n')
            self.assertEqual(params['runInApp'], setup)
            self.assertFalse(params['ShowWhenRun'])
            if setup:
                self.assertNotIn('parameter', params)
                self.assertEqual(len(decoded['WFWorkflowActions']), 2)

    def test_network_values_reference_actual_actions(self):
        _, workflow = build.workflow()
        actions = workflow['WFWorkflowActions']
        wifi, address, dictionary, script = [a['WFWorkflowActionParameters'] for a in actions[1:]]
        self.assertEqual(wifi['WFWiFiDetail'], 'Network Name')
        self.assertEqual(address['WFIPAddressSourceOption'], 'Local')
        self.assertEqual(address['WFIPAddressTypeOption'], 'IPv4')
        fields = dictionary['WFItems']['Value']['WFDictionaryFieldValueItems']
        for field, key, source in zip(fields, ['ssid', 'ip'], [wifi, address]):
            self.assertEqual(field['WFKey']['Value']['string'], key)
            attachment = field['WFValue']['Value']['attachmentsByRange']['{0, 1}']
            self.assertEqual(attachment['OutputUUID'], source['UUID'])
            self.assertEqual(attachment['Type'], 'ActionOutput')
        self.assertEqual(script['parameter']['Value']['OutputUUID'], dictionary['UUID'])

    def test_only_expected_actions_and_unique_identifiers(self):
        for setup in (True, False):
            _, workflow = build.workflow(setup)
            actions = workflow['WFWorkflowActions']
            ids = [a['WFWorkflowActionParameters']['UUID'] for a in actions]
            self.assertEqual(len(ids), len(set(ids)))
            self.assertEqual(actions[-1]['WFWorkflowActionIdentifier'],
                             'dk.simonbs.Scriptable.RunScriptInlineIntent')
            self.assertFalse(workflow['WFWorkflowImportQuestions'])
            self.assertFalse(workflow['WFWorkflowHasShortcutInputVariables'])

    def test_diagnostic_flag_and_visible_result(self):
        name, workflow = build.workflow(diagnostic=True)
        actions = workflow['WFWorkflowActions']
        fields = actions[3]['WFWorkflowActionParameters']['WFItems']['Value']['WFDictionaryFieldValueItems']
        self.assertEqual(fields[-1]['WFKey']['Value']['string'], 'diagnostic')
        self.assertEqual(fields[-1]['WFValue']['Value']['string'], '1')
        self.assertEqual(actions[-1]['WFWorkflowActionIdentifier'], 'is.workflow.actions.showresult')
        attachment = actions[-1]['WFWorkflowActionParameters']['Text']['Value']['attachmentsByRange']['{0, 1}']
        self.assertEqual(attachment['OutputUUID'], actions[-2]['WFWorkflowActionParameters']['UUID'])
        self.assertIn('诊断', name)


if __name__ == '__main__':
    unittest.main()
