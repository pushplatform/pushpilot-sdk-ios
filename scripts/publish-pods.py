"""Publish the extension before the SDK. No writes without --publish."""
import argparse
import json
import os
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PODS = ('PushPlatformExtension', 'PushPlatformSDK')


def run(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def versions():
    result = {}
    for name in PODS:
        spec = json.loads(run('pod', 'ipc', 'spec', name + '.podspec'))
        version = spec['version']
        if not re.fullmatch(r'\d+\.\d+\.\d+', version) or spec['name'] != name:
            raise SystemExit(f'Invalid pod specification for {name}')
        if spec['source'] != {'git': 'https://github.com/pushplatform/pushpilot-sdk-ios.git', 'tag': f'v{version}'}:
            raise SystemExit(f'Unexpected source for {name}')
        if name == 'PushPlatformSDK' and spec['dependencies']['PushPlatformExtension'] != [version]:
            raise SystemExit('Extension dependency must match SDK version')
        result[name] = version
    if len(set(result.values())) != 1:
        raise SystemExit('Pod versions differ')
    return result[PODS[0]]


def published(name, version):
    data = json.loads(run('curl', '-fsSL', '--retry', '3', '--max-time', '45',
                          f'https://trunk.cocoapods.org/api/v1/pods/{name}'))
    return any(item['name'] == version for item in data['versions'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--publish', action='store_true')
    args = parser.parse_args()
    version = versions()
    if args.publish:
        if not os.environ.get('COCOAPODS_TRUNK_TOKEN'):
            raise SystemExit('COCOAPODS_TRUNK_TOKEN is required')
        tag = f'refs/tags/v{version}'
        if run('git', 'rev-parse', '--verify', tag + '^{commit}') != run('git', 'rev-parse', 'HEAD'):
            raise SystemExit(f'{tag} does not match the selected release commit')
    for name in PODS:
        if published(name, version):
            print(f'{name} {version} already present in Trunk', flush=True)
            continue
        print(f'{name} {version} pending', flush=True)
        if args.publish:
            subprocess.run(['pod', 'trunk', 'push', name + '.podspec', '--allow-warnings', '--synchronous'],
                           cwd=ROOT, check=True)


if __name__ == '__main__':
    main()
