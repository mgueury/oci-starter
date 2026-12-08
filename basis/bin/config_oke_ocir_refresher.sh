#!/usr/bin/env bash
# Administrator-only, repeatable setup of the shared bastion credential refresher.
set -eo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
. "$SCRIPT_DIR/../starter.sh" env -no-auto -silent
set +x
if [ "${TF_VAR_bastion_user:-opc}" != opc ]; then
    echo 'Registry refresher setup requires the bastion administrator.' >&2
    exit 1
fi
OCI_REFRESH_KEY=${OKE_OCID: -12}
if [[ ! "$OCI_REFRESH_KEY" =~ ^[a-zA-Z0-9]{12}$ ]]; then
    echo 'The OKE cluster OCID must end with 12 alphanumeric characters.' >&2
    exit 1
fi
export OCI_REFRESH_KEY
export OCI_REFRESH_STAGE
OCI_REFRESH_STAGE=$(mktemp -d)
chmod 700 "$OCI_REFRESH_STAGE"
trap 'rm -rf "$OCI_REFRESH_STAGE"' EXIT
SSH=(ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -i "$TF_VAR_ssh_private_path" "opc@$BASTION_IP")
"${SSH[@]}" 'curl -fsS -H "Authorization: Bearer Oracle" http://169.254.169.254/opc/v2/instance/' > "$OCI_REFRESH_STAGE/instance.json"
export OCI_REFRESH_INSTANCE
OCI_REFRESH_INSTANCE=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["id"])' "$OCI_REFRESH_STAGE/instance.json")
# OCI IAM policy is provisioned by the tenancy administrator. Never create or
# rewrite tenancy policies or dynamic groups as a side effect of installation.
echo 'Using pre-provisioned bastion instance-principal IAM permissions.'
# Bootstrap the named resources, then restrict the unattended writer to them.
python3 - <<'PY'
import json,os,subprocess
from pathlib import Path
e=os.environ;stage=Path(e['OCI_REFRESH_STAGE']);key=e['OCI_REFRESH_KEY'];runtime='/opt/oci-starter/ocir-refresh/'+key
k=['kubectl','-n','default']
def apply(obj):subprocess.run(k+['apply','-f','-'],input=json.dumps(obj),universal_newlines=True,check=True,stdout=subprocess.DEVNULL)
for kind,name in [('secret','ocirsecret'),('configmap','ocir-refresh-status')]:
 r=subprocess.run(k+['get',kind,name,'--ignore-not-found','-o','name'],universal_newlines=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,check=True)
 if not r.stdout.strip():
  obj={'apiVersion':'v1','kind':kind.capitalize() if kind=='secret' else 'ConfigMap','metadata':{'name':name,'namespace':'default'}}
  if kind=='secret':obj.update(type='kubernetes.io/dockerconfigjson',data={'.dockerconfigjson':'eyJhdXRocyI6e319'})
  apply(obj)
role='oci-starter-ocir-refresher'
apply({'apiVersion':'rbac.authorization.k8s.io/v1','kind':'Role','metadata':{'name':role,'namespace':'default'},'rules':[{'apiGroups':[''],'resources':['secrets'],'resourceNames':['ocirsecret'],'verbs':['get','update','patch']},{'apiGroups':[''],'resources':['configmaps'],'resourceNames':['ocir-refresh-status'],'verbs':['get','update','patch']}]})
apply({'apiVersion':'rbac.authorization.k8s.io/v1','kind':'RoleBinding','metadata':{'name':role,'namespace':'default'},'roleRef':{'apiGroup':'rbac.authorization.k8s.io','kind':'Role','name':role},'subjects':[{'kind':'User','apiGroup':'rbac.authorization.k8s.io','name':e['OCI_REFRESH_INSTANCE']}]})
(stage/'config.json').write_text(json.dumps({'cluster_id':e['OKE_OCID'],'registry':e['OCIR_HOST'],'region':e['TF_VAR_region'],'namespace':'default','kubeconfig':runtime+'/kubeconfig','state_dir':'/var/lib/oci-starter/ocir-refresh/'+key}))
(stage/'run.sh').write_text('#!/bin/bash\nset -euo pipefail\nexport PATH=/usr/local/bin:/usr/bin:/bin:/home/opc/bin\nexport OCI_STARTER_SKIP_COMPUTE_ENV=true\n. '+runtime+'/shared_compute.sh\nif [ "${1:-}" = status ]; then ocir_secret_manage status '+runtime+'/config.json; else ocir_refresh_run '+runtime+'/config.json; fi\n')
PY
cp "$BIN_DIR/compute/shared_compute.sh" "$BIN_DIR/compute/ocir_secret_refresh.py" "$OCI_REFRESH_STAGE/"
REMOTE_STAGE=$("${SSH[@]}" 'umask 077; mktemp -d /home/opc/ocir-refresh-setup.XXXXXX')
# Transfer only this dedicated runtime, never Terraform variables or user credentials.
scp -q -o BatchMode=yes -o StrictHostKeyChecking=yes -i "$TF_VAR_ssh_private_path" \
    "$OCI_REFRESH_STAGE/shared_compute.sh" "$OCI_REFRESH_STAGE/ocir_secret_refresh.py" \
    "$OCI_REFRESH_STAGE/config.json" "$OCI_REFRESH_STAGE/run.sh" "opc@$BASTION_IP:$REMOTE_STAGE/"
"${SSH[@]}" "OCI_STARTER_SKIP_COMPUTE_ENV=true; export OCI_STARTER_SKIP_COMPUTE_ENV; . '$REMOTE_STAGE/shared_compute.sh'; ocir_refresh_install '$REMOTE_STAGE' '$OCI_REFRESH_KEY'"
"${SSH[@]}" "rm -rf '$REMOTE_STAGE'"
