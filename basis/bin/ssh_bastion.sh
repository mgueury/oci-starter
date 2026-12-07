#!/usr/bin/env bash
if [ "$PROJECT_DIR" == "" ]; then
  echo "ERROR: PROJECT_DIR undefined. Please use starter.sh ssh bastion"
  exit 1
fi  
cd $PROJECT_DIR
. starter.sh env -silent -ssh-only || exit $?

ssh -o IdentitiesOnly=yes -i "$TF_VAR_ssh_private_path" "${TF_VAR_bastion_user:-opc}@$BASTION_IP" "$@"
