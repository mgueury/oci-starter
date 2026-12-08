#!/usr/bin/env bash
if [ "$PROJECT_DIR" == "" ]; then
    echo "ERROR: PROJECT_DIR undefined. Please use starter.sh deploy bastion"
    exit 1
fi

cd "$PROJECT_DIR" || exit 1
. starter.sh env -silent

export TF_VAR_bastion_user="${TF_VAR_bastion_user:-opc}"

# A full project running on this bastion installs its own schema directly.
if is_local_bastion; then
    [ "$TF_VAR_bastion_user" = opc ] || export TF_VAR_developer_bastion=true
    if [ -f "$PROJECT_DIR/src/app/db/install.sh" ]; then
        (cd "$PROJECT_DIR/src/app/db" && ./install.sh) || exit $?
    fi
    deploy_catalog_metadata
    exit $?
fi

# Developer builds use only their own SSH account and existing database tools.
# The administrator's compute installation path below remains available to opc.
if [ "$TF_VAR_bastion_user" != opc ]; then
    set -eo pipefail
    umask 077
    if [ "$TF_VAR_deploy_type" != kubernetes ] || [ "$TF_VAR_build_host" = bastion ]; then
        echo 'Developer bastion mode requires local Kubernetes application builds.' >&2
        exit 1
    fi
    if [ ! -d src/app/db ]; then deploy_catalog_metadata; exit $?; fi
    command -v rsync >/dev/null || { echo 'Install rsync on the laptop.' >&2; exit 1; }
    developer_host="$TF_VAR_bastion_user@$BASTION_IP"
    ssh_options=(-o BatchMode=yes -o StrictHostKeyChecking=yes -i "$TF_VAR_ssh_private_path")
    # Check tools before sending any source or credentials. Never install as a developer.
    ssh "${ssh_options[@]}" "$developer_host" 'set -e
command -v sqlplus >/dev/null || { echo "SQL*Plus is missing; ask the administrator to install it on the bastion." >&2; exit 1; }
command -v rsync >/dev/null || { echo "rsync is missing; ask the administrator to install it on the bastion." >&2; exit 1; }
for path in "$HOME/compute" "$HOME/app" "$HOME/app/db" "$HOME/target"; do
    if test -L "$path"; then
        echo "Refusing symlinked database staging directory" >&2
        exit 1
    fi
done
umask 077
mkdir -p "$HOME/compute" "$HOME/app/db" "$HOME/target"
chmod 700 "$HOME/compute" "$HOME/app" "$HOME/app/db" "$HOME/target"'
    BASTION_DIR="$TARGET_DIR/bastion"
    rm -rf "$BASTION_DIR"
    mkdir -p "$BASTION_DIR/compute" "$BASTION_DIR/app/db"
    cp "$BIN_DIR/compute/shared_compute.sh" "$BIN_DIR/compute/ocir_secret_refresh.py" \
        "$BIN_DIR/compute/rebuild.sh" "$BASTION_DIR/compute/"
    rsync -a --exclude='ssh_key*' --exclude='*.pem' --exclude='*.key' --exclude='.env*' --exclude='__pycache__' src/app/db/ "$BASTION_DIR/app/db/"
    # Export only database-build settings, never the laptop's SSH/API private keys,
    # kubeconfig, administrator SSO settings, or the full Terraform runtime.
    export TF_VAR_developer_bastion=true
    : > "$BASTION_DIR/compute/tf_vars.sh"
    for setting in TF_VAR_prefix TF_VAR_deploy_type TF_VAR_app_mode TF_VAR_build_host TF_VAR_db_type TF_VAR_db_user TF_VAR_db_password TF_VAR_bastion_user TF_VAR_developer_bastion DB_USER DB_PASSWORD DB_URL JDBC_URL; do
        printf 'export %s=%q\n' "$setting" "${!setting}" >> "$BASTION_DIR/compute/tf_vars.sh"
    done
    cat > "$BASTION_DIR/compute/tf_env.sh" <<'ENV'
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/tf_vars.sh"
ENV
    find "$BASTION_DIR" -type d -exec chmod 700 {} +
    find "$BASTION_DIR" -type f -exec chmod 600 {} +
    # Preserve executable DB installers without exposing credentials to the group.
    find "$BASTION_DIR" -type f -name '*.sh' -exec chmod 700 {} +
    chmod 600 "$BASTION_DIR/compute/tf_env.sh" "$BASTION_DIR/compute/tf_vars.sh"
    printf -v developer_transport 'ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -i %q' "$TF_VAR_ssh_private_path"
    rsync -a --delete -e "$developer_transport" "$BASTION_DIR/compute/" "$developer_host:compute/"
    rsync -a --delete -e "$developer_transport" "$BASTION_DIR/app/db/" "$developer_host:app/db/"
    ssh "${ssh_options[@]}" "$developer_host" 'set -eo pipefail; umask 077; bash "$HOME/compute/rebuild.sh" 2>&1 | tee "$HOME/compute/database-build.log"'
    deploy_catalog_metadata
    exit 0
fi

# -- scp_or_rsync ------------------------------------------------------------
function scp_or_rsync() {
    if command -v rsync &> /dev/null; then

        # Check whether rsync exists (Not installed by default on OL10)
        if ! ssh -o StrictHostKeyChecking=no -i $TF_VAR_ssh_private_path "${TF_VAR_bastion_user}@$BASTION_IP" 'command -v rsync >/dev/null 2>&1'; then
            echo "rsync not found. Installing..."

            if ! ssh -o StrictHostKeyChecking=no -i $TF_VAR_ssh_private_path "${TF_VAR_bastion_user}@$BASTION_IP" 'sudo dnf install -y rsync'; then
                echo "rsync installation failed"
                return 1 
            fi
        fi

        rsync -av -e "ssh -o StrictHostKeyChecking=no -i $TF_VAR_ssh_private_path" $1 ${TF_VAR_bastion_user}@$BASTION_IP:.
    else
        scp -r -o StrictHostKeyChecking=no -i $TF_VAR_ssh_private_path $1 ${TF_VAR_bastion_user}@$BASTION_IP:.
    fi
}

# -- setup_bastion_dir -------------------------------------------------------
function setup_bastion_dir() {
    if [ "$TF_VAR_deploy_type" == "public_compute" ] && [ "$TF_VAR_build_host" != "bastion" ]; then
        BASTION_DIR=$TARGET_DIR/compute
    else 
        BASTION_DIR=$TARGET_DIR/bastion
        rm -Rf $BASTION_DIR
    fi 

    mkdir -p $BASTION_DIR/app
    cp -R $BIN_DIR/compute $BASTION_DIR/.
    if [ "$TF_VAR_build_host" == "bastion" ]; then
        cp -R src/app $BASTION_DIR/.
        if [ "$TF_VAR_deploy_type" == "kubernetes" ]; then
            if [ "$TERRAFORM_COMMON_DIR" != "" ]; then
                cp $TERRAFORM_COMMON_DIR/target/kubeconfig_starter $BASTION_DIR/compute
            else 
                cp $TARGET_DIR/kubeconfig_starter $BASTION_DIR/compute
            fi
        fi
    elif [ -d src/app/db ]; then
        cp -R src/app/db $BASTION_DIR/app/.
    fi
    # tf_env.sh + tf_vars.sh
    cp $TARGET_DIR/tf_*.sh $BASTION_DIR/compute/.
    if [ ! -f $TARGET_DIR/tf_env.sh ] && [ $TERRAFORM_COMMON_DIR != "" ]; then
        cp $TERRAFORM_COMMON_DIR/target/tf_env.sh $BASTION_DIR/compute/.
    fi    

    if [ "$TF_VAR_deploy_type" == "public_compute" ]; then
        if [ -d src/compute ]; then 
            cp -R src/compute/* $BASTION_DIR/.
        fi
    fi
}

# -- scp_bastion -------------------------------------------------------------
function scp_bastion() {
    # If 
    # - During TestSuite
    # - Public_compute got his own bastion (=compute) and does not need to lock it.
    # - Build is done on Bastion
    # - This takes as condition that an normal build did happen on the bastion before and has copied the compute/test_bastion_lock.sh before
    # Get Lock CleanUp
    ssh -o StrictHostKeyChecking=no -i $TF_VAR_ssh_private_path ${TF_VAR_bastion_user}@$BASTION_IP "echo"
    RESULT=$?       
    if [ $RESULT -eq 0 ]; then
        echo "Success - SSH Bastion - echo"
    else
        return 1 
    fi
    {%- if test_name and deploy_type!="public_compute" %}
    ssh -o StrictHostKeyChecking=no -i $TF_VAR_ssh_private_path opc@$BASTION_IP "bash compute/test_bastion_lock.sh $TEST_NAME"   
    RESULT=$?       
    if [ $RESULT -eq 0 ]; then
        echo "Success - lock $BASTION_DIR"
    else
        echo "Warning - lock failed $BASTION_DIR"
    fi
    {%- endif %}
    scp_or_rsync "$BASTION_DIR/*"
    RESULT=$?
    if [ $RESULT -eq 0 ]; then
        echo "Success - scp $BASTION_DIR"
    else
        return 1 
    fi
}

# Try 5 times to copy the files / wait 5 secs between each try
i=0
setup_bastion_dir
while [ true ]; do
    scp_bastion
    if [ $? -eq 0 ]; then
        break;
    elif [ "$i" == "12" ]; then
        echo "deploy_bastion.sh: Maximum number of scp retries, ending."
        error_exit
    fi
    echo "Warning - scp_bastion failed. Retrying in 5 secs."
    sleep 5
    i=$(($i+1))
done

ssh -o StrictHostKeyChecking=no -i $TF_VAR_ssh_private_path ${TF_VAR_bastion_user}@$BASTION_IP "set -o pipefail; bash compute/compute_install.sh 2>&1 | tee compute/compute_install.log"
exit_on_error "Deploy Bastion - ssh"

deploy_catalog_metadata || exit $?
