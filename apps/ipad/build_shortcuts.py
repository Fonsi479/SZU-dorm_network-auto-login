#!/usr/bin/env python3
"""Build signed, self-contained iPad shortcuts. Does not execute either workflow."""
import argparse
from pathlib import Path
import plistlib
import subprocess
import tempfile
from uuid import NAMESPACE_URL, uuid5

ROOT = Path(__file__).resolve().parent


def uid(name):
    return str(uuid5(NAMESPACE_URL, 'szunet-ipad/' + name)).upper()


def token(string, attachment=None):
    value = {'string': string}
    if attachment:
        value['attachmentsByRange'] = {'{0, 1}': attachment}
    return {'Value': value, 'WFSerializationType': 'WFTextTokenString'}


def output(name):
    return {'Type': 'ActionOutput', 'OutputUUID': uid(name), 'OutputName': name}


def action(identifier, name, **parameters):
    return {'WFWorkflowActionIdentifier': identifier,
            'WFWorkflowActionParameters': {'UUID': uid(name), **parameters}}


def workflow(setup=False, diagnostic=False):
    source = (ROOT / 'SZU-Dorm.js').read_text()
    script = source.split('// Node imports only the pure protocol functions;', 1)[0]
    script += 'return await SZUDorm.main(true);\n'
    name = '深大宿舍网-设置账号' if setup else ('深大宿舍网-诊断' if diagnostic else '深大宿舍网-自动登录')
    actions = [action('is.workflow.actions.comment', name + '-说明',
                      WFCommentActionText=(
                          '需要安装 Scriptable。此快捷指令内嵌完整脚本，无需复制代码。'
                          '先运行“深大宿舍网-设置账号”，再把“深大宿舍网-自动登录”'
                          '用于连接 SZU_CTC&CMCC 的个人自动化。账号只在 iPad 上输入。'
                          '实验版本：Wi-Fi 重连触发一次检查，不提供持续后台保活；'
                          '首次使用需在 iPad 确认系统权限。'))]
    params = {'script': script, 'runInApp': setup, 'ShowWhenRun': False}
    if not setup:
        actions += [
            action('is.workflow.actions.getwifi', '宿舍 Wi-Fi',
                   WFNetworkDetailsNetwork='Wi-Fi', WFWiFiDetail='Network Name'),
            action('is.workflow.actions.getipaddress', '本机 IPv4',
                   WFIPAddressSourceOption='Local', WFIPAddressTypeOption='IPv4'),
            action('is.workflow.actions.dictionary', '当前网络', WFItems={
                'Value': {'WFDictionaryFieldValueItems': [
                    {'WFItemType': 0, 'WFKey': token(key),
                     'WFValue': token('\ufffc', output(source))}
                    for key, source in [('ssid', '宿舍 Wi-Fi'), ('ip', '本机 IPv4')]
                ]}, 'WFSerializationType': 'WFDictionaryFieldValue',
            }),
        ]
        params['parameter'] = {
            'Value': output('当前网络'), 'WFSerializationType': 'WFTextTokenAttachment',
        }
        if diagnostic:
            actions[-1]['WFWorkflowActionParameters']['WFItems']['Value']['WFDictionaryFieldValueItems'].append({
                'WFItemType': 0, 'WFKey': token('diagnostic'), 'WFValue': token('1'),
            })
    actions.append(action('dk.simonbs.Scriptable.RunScriptInlineIntent', name + '-运行', **params))
    if diagnostic:
        actions.append(action('is.workflow.actions.showresult', name + '-结果',
                              Text=token('\ufffc', output(name + '-运行'))))
    return name, {
        'WFWorkflowName': name,
        'WFWorkflowClientVersion': '1307.2',
        'WFWorkflowMinimumClientVersion': 1113,
        'WFWorkflowMinimumClientVersionString': '1113',
        'WFWorkflowIcon': {'WFWorkflowIconStartColor': 4282601983, 'WFWorkflowIconGlyphNumber': 59511},
        'WFWorkflowActions': actions,
        'WFWorkflowImportQuestions': [],
        'WFWorkflowInputContentItemClasses': [],
        'WFWorkflowOutputContentItemClasses': [],
        'WFWorkflowTypes': [],
        'WFQuickActionSurfaces': [],
        'WFWorkflowHasShortcutInputVariables': False,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=ROOT / 'shortcuts')
    parser.add_argument('--unsigned', action='store_true', help='For offline structure inspection only')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='szunet-shortcut-') as temporary:
        completed = []
        signed_directory = Path(temporary) / 'signed'
        signed_directory.mkdir()
        for setup, diagnostic in ((True, False), (False, False), (False, True)):
            name, data = workflow(setup, diagnostic)
            destination = args.output / (name + '.shortcut')
            source = Path(temporary) / (name + '.shortcut')
            source.write_bytes(plistlib.dumps(data, fmt=plistlib.FMT_BINARY, sort_keys=False))
            if args.unsigned:
                completed.append((destination, source))
            else:
                signed = signed_directory / destination.name
                subprocess.run(['shortcuts', 'sign', '--mode', 'anyone',
                                '--input', str(source), '--output', str(signed)], check=True)
                completed.append((destination, signed))
        # Signing can fail remotely. Publish no files until every signature is ready.
        for destination, source in completed:
            destination.write_bytes(source.read_bytes())
            print(destination)


if __name__ == '__main__':
    main()
