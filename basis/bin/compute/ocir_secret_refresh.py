"""Manage the Kubernetes OCIR image-pull secret and renewal status."""

import base64
import datetime
import json
import os
import subprocess
import sys
import time
from pathlib import Path


SECRET = 'ocirsecret'
STATUS = 'ocir-refresh-status'
MANAGED = 'oci-starter.oracle.com/ocir-refresher'
EXPIRY = 'oci-starter.oracle.com/token-expires-at'


class Failure(Exception):
    """An error safe to publish in the renewal status."""


def now():
    return int(time.time())


def iso(timestamp):
    return datetime.datetime.fromtimestamp(timestamp, datetime.timezone.utc).isoformat()


def token_expiry(token):
    try:
        part = token.split('.')[1]
        expiry = json.loads(base64.urlsafe_b64decode(part + '=' * (-len(part) % 4)))['exp']
        if type(expiry) not in (int, float):
            raise ValueError()
        return int(expiry)
    except (ValueError, KeyError, IndexError, TypeError, OverflowError):
        raise Failure('Registry token has no valid expiry') from None


class SecretRefresh:
    def __init__(self, config):
        self.config = config
        self.host = config.get('registry') or os.environ.get('OCIR_HOST', '')
        self.region = config.get('region') or os.environ.get('TF_VAR_region', '')
        self.namespace = config.get('namespace', 'default')
        state_dir = config.get('state_dir')
        self.state_path = Path(state_dir) / 'status.json' if state_dir else None
        self.status = {}

    def local_status(self):
        if self.state_path and self.state_path.exists():
            return self.state_path.read_text()
        return '{}'

    def kube(self, *args, payload=None):
        env = dict(os.environ)
        if self.config:
            env['OCI_CLI_AUTH'] = 'instance_principal'
            env['KUBECONFIG'] = self.config['kubeconfig']
        try:
            return subprocess.run(
                ['kubectl', '--request-timeout=15s', '-n', self.namespace, *args],
                input=json.dumps(payload) if payload is not None else None,
                universal_newlines=True, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, timeout=25, env=env,
            )
        except (OSError, subprocess.TimeoutExpired):
            raise Failure('Command unavailable or timed out') from None

    def read(self, kind, name):
        result = self.kube('get', kind, name, '--ignore-not-found', '-o', 'json')
        if result.returncode:
            if 'Unauthorized' in result.stderr or 'must be logged in' in result.stderr:
                raise Failure('OKE authentication denied; verify bastion instance-principal CLUSTER_USE permission')
            if 'Forbidden' in result.stderr:
                raise Failure(f'Kubernetes RBAC denied the named {kind}; verify the refresher RoleBinding')
            raise Failure(f'Kubernetes {kind} read failed')
        return json.loads(result.stdout) if result.stdout.strip() else None

    def write(self, obj):
        action = 'replace' if obj['metadata'].get('resourceVersion') else 'create'
        result = self.kube(action, '-f', '-', '-o', 'name', payload=obj)
        if result.returncode:
            raise Failure(f"Kubernetes {obj['kind']} update failed or conflicted")

    def acquire_token(self):
        env = dict(os.environ)
        if self.config:
            env['OCI_CLI_AUTH'] = 'instance_principal'
        try:
            # Use the same exported helper as Docker login.
            result = subprocess.run(
                ['/bin/bash', '-c', 'ocir_acquire_token "$@"', 'ocir_acquire_token', self.host, self.region],
                env=env, check=True, universal_newlines=True,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=90,
            )
        except (OSError, subprocess.SubprocessError):
            raise Failure('Fresh registry token acquisition or lifetime validation failed') from None
        return result.stdout.strip()

    def publish(self):
        if self.state_path:
            self.state_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            temp = self.state_path.with_suffix('.tmp')
            with temp.open('w') as stream:
                temp.chmod(0o600)
                json.dump(self.status, stream)
            temp.replace(self.state_path)

        configmap = self.read('configmap', STATUS)
        if configmap is None:
            raise Failure('Renewal status ConfigMap is missing; rerun administrator setup')
        configmap['data'] = {'status.json': json.dumps(self.status)}
        self.write(configmap)

    def update_secret(self, secret, token, username, managed=False):
        expiry = token_expiry(token) if username == 'BEARER_TOKEN' else None
        auth = {
            'username': username,
            'password': token,
            'auth': base64.b64encode(f'{username}:{token}'.encode()).decode(),
        }
        if secret is None:
            secret = {
                'apiVersion': 'v1',
                'kind': 'Secret',
                'metadata': {'name': SECRET, 'namespace': self.namespace},
            }

        data = secret.setdefault('data', {})
        # Preserve the authentication entries for other registries.
        try:
            docker = json.loads(base64.b64decode(data.get('.dockerconfigjson', 'e30=')))
        except (ValueError, TypeError):
            raise Failure('Existing Docker configuration is invalid') from None
        docker.setdefault('auths', {})[self.host] = auth
        secret['type'] = 'kubernetes.io/dockerconfigjson'
        data['.dockerconfigjson'] = base64.b64encode(json.dumps(docker).encode()).decode()

        annotations = secret['metadata'].setdefault('annotations', {})
        # Remove any credential copy left behind by a previous kubectl apply.
        annotations.pop('kubectl.kubernetes.io/last-applied-configuration', None)
        if expiry:
            annotations[EXPIRY] = iso(expiry)
        else:
            annotations.pop(EXPIRY, None)
        if managed:
            annotations[MANAGED] = 'bastion'
        self.write(secret)
        return expiry

    def ensure(self, secret):
        annotations = (secret or {}).get('metadata', {}).get('annotations', {})
        if annotations.get(MANAGED) == 'bastion':
            try:
                # iso() writes UTC timestamps; accept both UTC suffix forms.
                expiry = int(datetime.datetime.strptime(
                    annotations[EXPIRY].replace('+00:00', 'Z'),
                    '%Y-%m-%dT%H:%M:%SZ',
                ).replace(tzinfo=datetime.timezone.utc).timestamp())
            except (KeyError, ValueError, TypeError):
                raise Failure('Managed registry expiry is unknown; check bastion renewal status') from None
            if expiry < now() + 600:
                raise Failure('Managed registry credential expires in under ten minutes; check bastion renewal status')
            print('Using bastion-managed ocirsecret; expires ' + iso(expiry))
            return

        token = os.environ.get('TF_VAR_auth_token')
        if token:
            namespace = os.environ.get('OBJECT_STORAGE_NAMESPACE', '')
            username = f"{namespace}/{os.environ.get('TF_VAR_username', '')}"
        else:
            token = self.acquire_token()
            username = 'BEARER_TOKEN'
        self.update_secret(secret, token, username)
        print('Updated ocirsecret in place')

    def record_check(self):
        self.status.update(
            checked_at=iso(now()), registry=self.host, namespace=self.namespace, interval_minutes=20,
        )

    def refresh(self, secret):
        try:
            self.status = json.loads(self.local_status())
        except ValueError:
            self.status = {}
        self.record_check()
        if secret is None:
            raise Failure('Registry secret is missing; rerun administrator setup')
        expiry = self.update_secret(secret, self.acquire_token(), 'BEARER_TOKEN', managed=True)
        self.status.update(last_success_at=iso(now()), expires_at=iso(expiry), outcome='success', failure=None)
        self.publish()
        print(f'{iso(now())} Registry credential renewed; expires {iso(expiry)}')

    def report_failure(self, message):
        # On early failures preserve the last successful local status.
        if not self.status:
            try:
                self.status = json.loads(self.local_status())
            except (OSError, ValueError):
                pass
        self.record_check()
        self.status.update(outcome='failed', failure=message)
        try:
            self.publish()
        except Exception:
            print(f'{iso(now())} Renewal status could not be published to Kubernetes', file=sys.stderr)


def main(args):
    if not args or args[0] not in ('ensure', 'refresh', 'status') or len(args) > 2:
        print('Usage: ocir_secret_refresh.py {ensure|refresh|status} [config.json]', file=sys.stderr)
        return 2

    mode = args[0]
    refresher = None
    try:
        config = json.loads(Path(args[1]).read_text()) if len(args) == 2 else {}
        refresher = SecretRefresh(config)
        if not refresher.host or not refresher.region:
            raise Failure('Registry host and region are required')
        if mode == 'status':
            print(refresher.local_status())
        else:
            secret = refresher.read('secret', SECRET)
            if mode == 'ensure':
                refresher.ensure(secret)
            else:
                refresher.refresh(secret)
    except Exception as error:
        message = str(error) if isinstance(error, Failure) else 'Unexpected registry renewal failure'
        if mode == 'refresh' and refresher is not None:
            refresher.report_failure(message)
        print(f'{iso(now())} {message}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))