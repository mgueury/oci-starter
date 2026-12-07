#!/usr/bin/env python3
"""Download a catalog developer workspace and configure this computer's tooling."""
import argparse
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import venv

RUNTIME = '/u01/apps/terraform_common'
SKILL = '/usr/local/share/catalog/oci-starter-skill'


def command(args, **kwargs):
    result = subprocess.run(args, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, **kwargs)
    if result.returncode:
        # OCI and build environment errors may include credentials.
        raise RuntimeError(Path(str(args[0])).name + ' failed; check connectivity, prerequisites and your OCI permissions')
    return result.stdout


def connection(args):
    return ['-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes', '-o', 'StrictHostKeyChecking=yes',
            '-o', 'ConnectTimeout=15', '-i', str(args.key), '-l', args.username]


def download(args, source, destination, excludes=()):
    ssh = shlex.join(['ssh', *connection(args)])
    # Linux shared-project setgid modes cannot be applied to every macOS parent.
    # Keep executable bits, clear special bits, then apply private local modes below.
    command(['rsync', '-a', '--no-owner', '--no-group', '--chmod=ug-s,o-t', '--safe-links', *['--exclude=' + item for item in excludes],
             '-e', ssh, args.host + ':' + source, str(destination)])
    # macOS openrsync can retain setgid despite --chmod. Normalize the received
    # tree explicitly, preserving ordinary permissions and executable bits.
    destination = Path(destination)
    paths = [destination, *destination.rglob('*')] if destination.is_dir() and not destination.is_symlink() else [destination]
    for path in paths:
        mode = path.lstat().st_mode
        if not stat.S_ISLNK(mode) and mode & 0o7000:
            path.chmod(stat.S_IMODE(mode) & ~0o7000)


def metadata(common):
    code = 'import json,os; print(json.dumps({k:os.getenv(k, "") for k in ("OKE_OCID","TF_VAR_region","TF_VAR_compartment_ocid")}))'
    output = command(['bash', '-c', '. "$1/target/tf_env.sh"; exec "$2" -c "$3"',
                      'workspace', str(common), sys.executable, code])
    values = json.loads(output)
    if not all(values.values()):
        raise ValueError('Shared runtime is missing cluster, region or compartment settings; ask the administrator to reinstall it')
    return values


def install_local_key(args, common):
    destination = common / 'target/ssh_key_starter'
    if destination.is_symlink():
        raise ValueError('Workspace SSH key must not be a symlink')
    if destination.exists():
        if destination.read_bytes() != args.key.read_bytes():
            raise ValueError('Workspace SSH key differs; refusing to overwrite it')
    else:
        with args.key.open('rb') as source, open(
                destination, 'xb', opener=lambda path, flags: os.open(path, flags, 0o600)) as target:
            shutil.copyfileobj(source, target)
    destination.chmod(0o600)


def write_environment(args, workspace):
    text = '''# Developer laptop settings; shared build settings are in terraform_common/target.
export COMMON_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
export TF_VAR_build_host=terraform
export OCI_CLI_AUTH=api_key
'''
    for key, value in {'TF_VAR_bastion_user': args.username,
                       'OCI_CLI_PROFILE': args.oci_profile}.items():
        text += 'export ' + key + '=' + shlex.quote(value) + '\n'
    text += '''case ":$PATH:" in
    *":$COMMON_DIR/terraform_common/target/runtime-venv/bin:"*) ;;
    *) export PATH="$COMMON_DIR/terraform_common/target/runtime-venv/bin:$PATH" ;;
esac
'''
    path = workspace / 'terraform_common_env.sh'
    path.write_text(text)
    path.chmod(0o600)


def finish(args, workspace):
    common = workspace / 'terraform_common'
    values = metadata(common)
    environment = common / 'target/runtime-venv'
    venv.EnvBuilder(system_site_packages=True, with_pip=True).create(environment)
    python = environment / ('Scripts/python.exe' if os.name == 'nt' else 'bin/python')
    command([str(python), '-m', 'pip', 'install', 'PyYAML'])
    kubeconfig = common / 'target/kubeconfig_starter'
    # Generate to a fresh file, so a retry cannot merge another authentication context.
    with tempfile.TemporaryDirectory(prefix='kubeconfig-', dir=common / 'target') as directory:
        generated = Path(directory) / 'config'
        command(['oci', 'ce', 'cluster', 'create-kubeconfig', '--cluster-id', values['OKE_OCID'],
                 '--file', str(generated), '--region', values['TF_VAR_region'], '--token-version', '2.0.0',
                 '--kube-endpoint', 'PUBLIC_ENDPOINT', '--auth', 'api_key', '--profile', args.oci_profile,
                 '--with-auth-context'])
        generated.chmod(0o600)
        generated.replace(kubeconfig)
    for resource in ('deployments.apps', 'secrets', 'configmaps', 'httproutes.gateway.networking.k8s.io'):
        answer = command(['kubectl', '--kubeconfig', str(kubeconfig), 'auth', 'can-i', 'create', resource,
                          '--namespace', 'default'], env={**os.environ, 'OCI_CLI_AUTH': 'api_key',
                                                       'OCI_CLI_PROFILE': args.oci_profile}).strip()
        if answer != 'yes':
            raise ValueError('Your OCI/Kubernetes identity needs application deployment permissions; ask your administrator')
    command(['oci', 'artifacts', 'container', 'repository', 'list', '--compartment-id',
             values['TF_VAR_compartment_ocid'], '--limit', '1', '--auth', 'api_key', '--profile', args.oci_profile])
    # Prove both entrypoints work without inheriting a manually selected key.
    ssh_environment = dict(os.environ)
    for name in ('TF_VAR_ssh_private_path', 'TF_VAR_ssh_private_key', 'TF_VAR_bastion_user',
                 'PROJECT_DIR', 'BIN_DIR'):
        ssh_environment.pop(name, None)
    for directory in (workspace / args.project, common):
        starter = directory / 'starter.sh'
        if not starter.is_file() or not os.access(starter, os.X_OK):
            raise ValueError('Starter entrypoint is missing or not executable: ' + str(starter))
        try:
            command([str(starter), 'ssh', 'bastion', 'test "$(id -un)" = ' + shlex.quote(args.username)],
                    cwd=directory, env=ssh_environment)
        except RuntimeError as error:
            raise RuntimeError('Starter SSH verification failed from ' + directory.name
                               + '; check the workspace key and bastion account settings') from error



def setup(args):
    if not re.fullmatch(r'[a-z][a-z0-9._-]{0,30}', args.username) or args.username in {'opc', 'root', 'oracle', 'nobody'}:
        raise ValueError('Use your managed developer username')
    if not re.fullmatch(r'[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?', args.project):
        raise ValueError('Project names must use lowercase letters, numbers and hyphens (maximum 63 characters)')
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]*', args.host):
        raise ValueError('Use an SSH alias or host address without a username')
    args.key = args.key.expanduser().resolve(strict=True)
    if not args.key.is_file():
        raise ValueError('SSH private key is not a regular file')
    args.workspace = args.workspace.expanduser().absolute()
    if args.workspace.is_symlink():
        raise ValueError('Workspace must not be a symlink')
    for binary in ('ssh', 'rsync', 'bash', 'oci', 'kubectl', 'jq', 'wget'):
        if not shutil.which(binary):
            raise ValueError('Install the prerequisite command: ' + binary)
    engine = shutil.which('docker') or shutil.which('podman')
    if not engine:
        raise ValueError('Install Docker or Podman before building applications')
    try:
        command([engine, 'info'])
    except RuntimeError as error:
        raise ValueError('Start your Docker or Podman engine, then retry setup') from error
    identity = {'username': args.username, 'host': args.host, 'project': args.project,
                'key': str(args.key), 'oci_profile': args.oci_profile}
    marker = args.workspace / '.developer-workspace.json'
    if args.workspace.exists():
        if not args.resume:
            raise FileExistsError('Workspace already exists; use a new directory (or --resume for an incomplete setup created by this helper)')
        if marker.is_symlink() or not marker.is_file() or json.loads(marker.read_text()) != identity:
            raise ValueError('Resume requires the same helper-created workspace and connection arguments')
        for path in (args.workspace / 'terraform_common', args.workspace / 'terraform_common/target', args.workspace / 'terraform_common/target/runtime-venv'):
            if path.is_symlink():
                raise ValueError('Refusing symlinked runtime directories')
    else:
        if args.resume:
            raise ValueError('Workspace does not exist; omit --resume for initial setup')
        args.workspace.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='.developer-workspace-', dir=args.workspace.parent) as directory:
            stage = Path(directory) / 'workspace'
            common = stage / 'terraform_common'
            (common / 'target').mkdir(parents=True)
            (common / '.agents/skills/oci-starter-skill').mkdir(parents=True)
            download(args, RUNTIME + '/bin/', common / 'bin/')
            download(args, RUNTIME + '/starter.sh', common / 'starter.sh')
            for name in ('tf_env.sh', 'tf_vars.sh'):
                download(args, RUNTIME + '/target/' + name, common / 'target' / name)
            download(args, SKILL + '/', common / '.agents/skills/oci-starter-skill/')
            download(args, '/u01/apps/' + args.project + '/', stage / args.project,
                     ('target', '.git', '.oci', '.ssh', '.terraform', '.env*', '*.pem', '*.key', 'ssh_key_starter*',
                      'node_modules', '.venv', '__pycache__',
                      '.agents/skills/oci-starter-skill'))
            if not (stage / args.project / 'starter.sh').is_file() or not (stage / args.project / 'src/app').is_dir():
                raise ValueError('Project source is missing; first create the project with the catalog CLI')
            skills = stage / args.project / '.agents/skills'
            skills.mkdir(parents=True, exist_ok=True)
            (skills / 'oci-starter-skill').symlink_to('../../../terraform_common/.agents/skills/oci-starter-skill', target_is_directory=True)
            for path in stage.rglob('*'):
                if path.is_symlink():
                    continue
                path.chmod(0o700 if path.is_dir() or path.stat().st_mode & 0o111 else 0o600)
            install_local_key(args, common)
            write_environment(args, stage)
            (stage / '.gitignore').write_text(
                'terraform_common/target/\nterraform_common_env.sh\n.developer-workspace.json\n'
                'ssh_key_starter\nssh_key_starter.pub\n*.pem\n*.key\nWELCOME.txt\n')
            (stage / '.developer-workspace.json').write_text(json.dumps(identity, indent=2) + '\n')
            metadata(common)
            stage.chmod(0o700)
            stage.rename(args.workspace)
    try:
        install_local_key(args, args.workspace / 'terraform_common')
        finish(args, args.workspace)
    except Exception as error:
        raise RuntimeError(str(error) + '\nWorkspace files were retained. Correct the problem and repeat the same command with --resume.') from error
    print('Workspace ready: ' + str(args.workspace))
    print('SSH verified from both application and terraform_common directories.')
    print('Private key: ' + str(args.workspace / 'terraform_common/target/ssh_key_starter'))
    for directory in (args.workspace / args.project, args.workspace / 'terraform_common'):
        print('cd ' + shlex.quote(str(directory)))
        print('./starter.sh ssh bastion')
    print('Build from the local application directory:')
    print('cd ' + shlex.quote(str(args.workspace / args.project)))
    print('./starter.sh build app')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--host', required=True)
    parser.add_argument('--username', required=True)
    parser.add_argument('--key', required=True, type=Path)
    parser.add_argument('--workspace', required=True, type=Path)
    parser.add_argument('--project', required=True)
    parser.add_argument('--oci-profile', default='DEFAULT')
    parser.add_argument('--resume', action='store_true')
    args = parser.parse_args()
    os.umask(0o077)
    try:
        setup(args)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        parser.exit(1, 'ERROR: ' + str(error) + '\n')


if __name__ == '__main__':
    main()
