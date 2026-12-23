#!/usr/bin/env bash

# Should be called from starter.sh
if [ "$PROJECT_DIR" == "" ]; then
    echo "ERROR: PROJECT_DIR not set"
    exit 1
fi

# Use the selected OCI CLI profile for Terraform too.
if [ "${OCI_CLI_PROFILE:-}" != "" ] && [ "$OCI_CLI_CLOUD_SHELL" != "True" ]; then
    export OCI_CONFIG_FILE_PROFILE="$OCI_CLI_PROFILE"
fi

if [ "$BIN_DIR" == "" ]; then
    export BIN_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
fi

export TARGET_DIR="$PROJECT_DIR/target"

# -- run_starter_menu --------------------------------------------------------
run_starter_menu() (
    local command_file command
    command_file=$(mktemp "${TMPDIR:-/tmp}/oci-starter-menu.XXXXXXXX") || return 1
    trap 'rm -f -- "$command_file"' EXIT

    cd "$PROJECT_DIR" || return 1
    python3 "$BIN_DIR/starter_menu.py" "$command_file" || return $?
    if [[ -s "$command_file" ]]; then
        command=$(cat "$command_file") || return 1
        eval "$command"
    fi
)

case "$1" in
    config)
        if [ "$#" -ne 2 ] || [ "$2" != --json ]; then
            echo "Usage: ./starter.sh config --json" >&2
            exit 1
        fi
        . "$BIN_DIR/auto_env.sh" -no-auto -silent >/dev/null || exit $?
        . "$BIN_DIR/config.sh" --json
        exit $?
        ;;
    cleanup)
        "$BIN_DIR/cleanup.sh"
        exit $?
        ;;
    "")
        run_starter_menu
        exit $?
        ;;
    help) ;;
    *) mkdir -p "$TARGET_DIR/logs" ;;
esac

if [ "$DATE_POSTFIX" == "" ]; then
    DATE_POSTFIX=`date '+%Y%m%d-%H%M%S'`
    START_EPOCH=`date '+%s'`
fi
set -o pipefail

export ARG1=$1
export ARG2=$2
export ARG3=$3

. "$BIN_DIR/build_lock.sh"

# -- acquire_build_lock ------------------------------------------------------
acquire_build_lock() {
    build_lock_acquire "$1" || exit 1
    build_lock_register_cleanup
}

# -- git_commit_before_build -------------------------------------------------
# Save the project before deployment without including sibling projects in a
# parent repository. Respect Git ignore rules and the configured commit hooks.
git_commit_before_build() {
    local changes conflicts

    if ! command -v git >/dev/null 2>&1; then
        echo "Git checkpoint skipped: git is not installed."
        return 0
    fi
    if [ "$(git -C "$PROJECT_DIR" rev-parse --is-inside-work-tree 2>/dev/null)" != "true" ]; then
        echo "Git checkpoint skipped: project is not in a Git repository."
        return 0
    fi

    changes=$(git -C "$PROJECT_DIR" status --porcelain --untracked-files=normal -- .) || return 1
    if [[ "$changes" == "" ]]; then
        echo "Git checkpoint skipped: no project changes."
        return 0
    fi

    conflicts=$(git -C "$PROJECT_DIR" diff --name-only --diff-filter=U -- .) || return 1
    if [[ "$conflicts" != "" ]]; then
        echo "ERROR: resolve Git conflicts before deploying."
        exit 1
    fi

    echo "Committing project changes before deployment."
    git -C "$PROJECT_DIR" add -A -- . || return 1
    if [ -z "$(git -C "$PROJECT_DIR" config --get user.name)" ]; then
        git -C "$PROJECT_DIR" config --local user.name "OCI Starter Bot" || return 1
    fi
    if [ -z "$(git -C "$PROJECT_DIR" config --get user.email)" ]; then
        git -C "$PROJECT_DIR" config --local user.email "oci-starter@example.invalid" || return 1
    fi
    if ! git -C "$PROJECT_DIR" commit --only -m "OCI Starter checkpoint before deployment" -- .; then
        echo "ERROR: Git checkpoint failed; deployment stopped." >&2
        return 1
    fi
}

if [ "$ARG1" == "help" ]; then
    echo "--- BUILD ------------------------------------------------------------------------------------"
    echo "./starter.sh build                    - Build and deploy all"
    echo "./starter.sh build app                - Build the application (APP)"
    echo "./starter.sh config --json            - Report missing build inputs"
    echo "./starter.sh unlock                   - Remove a stale build lock"
    echo "--- DESTROY ----------------------------------------------------------------------------------"
    echo "./starter.sh destroy                  - Destroy all"
    echo "./starter.sh cleanup                  - Delete destroy archives and local caches"
    echo "--- SSH --------------------------------------------------------------------------------------"
    echo "target/ssh_key_starter                - SSH private key"
    echo "./starter.sh ssh compute              - SSH to compute (Deployment: Compute)"
    echo "./starter.sh ssh bastion              - SSH to bastion"
    echo "./starter.sh ssh db_node              - SSH to DB_NODE (Database: Oracle DB)"
    echo "--- START/STOP -------------------------------------------------------------------------------"
    echo "./starter.sh start                    - Start all resources"
    echo "./starter.sh stop                     - Stop all resources"
    echo "--- TERRAFORM (or RESOURCE MANAGER ) ---------------------------------------------------------"
    echo "./starter.sh terraform plan           - Plan"
    echo "./starter.sh terraform apply          - Apply"
    echo "./starter.sh terraform destroy        - Destroy"
    echo "--- GENERATE ---------------------------------------------------------------------------------"
    echo "./starter.sh generate auth_token      - Create OCI Auth Token (ex: docker login)"
    echo "--- DEPLOY -----------------------------------------------------------------------------------"
    echo "./starter.sh deploy bastion           - Deploy the bastion (+create DB tables)"
    echo "./starter.sh deploy compute           - Deploy APP and UI on Compute (Deployment: Compute)"
    echo "./starter.sh deploy oke               - Deploy APP and UI on OKE     (Deployment: Kubernetes)"
    echo "--- METADATA ---------------------------------------------------------------------------------"
    echo "./starter.sh metadata export_from_db  - Download this project's catalog metadata"
    echo "./starter.sh metadata import_in_db    - Import local metadata into the catalog (replace)"
    echo "--- KUBECTL ----------------------------------------------------------------------------------"
    echo "./starter.sh env                      - Set environment variable like KUBECONFIG for Kubernetes"
    echo "kubectl get pods                      - Example of a command to check the PODs"
    echo "--- LOGS -------------------------------------------------------------------------------------"
    echo "cat target/build.log                  - Show last build log"
    echo "cat target/destroy.log                - Show last destroy log"
    echo "--- HELP -------------------------------------------------------------------------------------"
    echo "https://www.ocistarter.com/"
    echo "https://www.ocistarter.com/help (tutorial + how to customize)"  
    echo 
    exit

elif [ "$ARG1" == "build" ]; then
    acquire_build_lock "build"
    if [ "$ARG2" = "--auto-approve" ]; then
        # Make Terraform fail on missing inputs instead of prompting for them.
        export TF_INPUT=0
        config_report=$("$PROJECT_DIR/starter.sh" config --json) || exit $?
        if ! jq -e '.ready' <<< "$config_report" >/dev/null; then
            printf '%s\n' "$config_report"
            exit 1
        fi
    fi
    git_commit_before_build || exit 1
    if [ "$ARG2" == "app" ] || [ ! -d "${PROJECT_DIR}/src/terraform" ]; then
        . ./starter.sh env -silent || exit $?
        build_deploy_apps || exit $?
        # Done
        if [ -f $PROJECT_DIR/src/done.sh ]; then
            $PROJECT_DIR/src/done.sh
        fi        
    else
        export LOG_NAME=$TARGET_DIR/logs/build.${DATE_POSTFIX}.log
        # Show the log and save it to target/build.log and target/logs
        ln -sf $LOG_NAME $TARGET_DIR/build.log
        $BIN_DIR/build_all.sh ${@:2} 2>&1 | tee $LOG_NAME
    fi    
elif [ "$ARG1" == "rm" ]; then
    acquire_build_lock "resource-manager"
    if [ "$ARG2" == "build" ]; then 
        export TF_VAR_infra_as_code="build_resource_manager"
        $BIN_DIR/terraform_apply.sh 
    elif [ "$ARG2" == "create" ]; then
        export TF_VAR_infra_as_code="create_resource_manager"
        $BIN_DIR/terraform_apply.sh 
    elif [ "$ARG2" == "" ]; then
        export TF_VAR_infra_as_code="distribute_resource_manager"
        $BIN_DIR/terraform_apply.sh 
    else 
        echo "Unknown command: $ARG1 $ARG2"
    fi    
elif [ "$ARG1" == "destroy" ]; then
    if [ "$2" != "--called_by_resource_manager" ]; then
        acquire_build_lock "destroy"
    fi    
    if [ -f $TARGET_DIR/resource_manager_stackid ]; then
        # From the shell that created a RM Stack
        $BIN_DIR/terraform_destroy.sh 
    elif [ "$TF_VAR_infra_as_code" == "from_resource_manager" ] && [ "$2" != "--called_by_resource_manager" ]; then
        # ./starter.sh destroy 
        # - with terraform stack in resource_manager (=from_resource_manager)
        # - called from Command Line 
        # - and not called by the resource_manager
        $BIN_DIR/terraform_destroy.sh 
    else 
        LOG_NAME=$TARGET_DIR/logs/destroy.${DATE_POSTFIX}.log
        # Show the log and save it to target/build.log and target/logs
        ln -sf $LOG_NAME $TARGET_DIR/destroy.log
        $BIN_DIR/destroy_all.sh ${@:2} 2>&1 | tee $LOG_NAME
    fi
elif [ "$ARG1" == "ssh" ]; then
    if [ "$ARG3" == "--help" ] || [ "$ARG3" == "-h" ]; then
        echo "Usage: ./starter.sh ssh $ARG2 [command]"
        echo
        echo "Open an interactive SSH session to the $ARG2, or run a command on it."
        echo
        echo "Example: ./starter.sh ssh $ARG2 'hostname && uptime'"
        exit 0
    fi

    if [ "$ARG2" == "compute" ]; then
        $BIN_DIR/ssh_compute.sh "${@:3}"
    elif [ "$ARG2" == "bastion" ]; then
        exec "$BIN_DIR/ssh_bastion.sh" "${@:3}"
    elif [ "$ARG2" == "db_node" ]; then
        $BIN_DIR/ssh_db_node.sh "${@:3}"
    else 
        echo "Unknown command: $ARG1 $ARG2"
    fi    
elif [ "$ARG1" == "destroy_build" ]; then
    acquire_build_lock "destroy-build"
    . $BIN_DIR/shared_bash_function.sh

    # Destroy
    LOG_NAME=$TARGET_DIR/logs/destroy.${DATE_POSTFIX}.log
    ln -sf $LOG_NAME $TARGET_DIR/destroy.log
    $BIN_DIR/destroy_all.sh ${@:2} 2>&1 | tee $LOG_NAME
    exit_on_error "destroy_all.sh"
    
    # Double check
    if [ -f $TARGET_DIR ]; then
        error_exit "target dir is still there..."
    fi

    # Pull
    git pull
    exit_on_error "git pull"
    
    # Cleanup target dir
    mkdir -p $TARGET_DIR/logs

    # Build
    git_commit_before_build || exit 1    
    LOG_NAME=$TARGET_DIR/logs/build.${DATE_POSTFIX}.log
    ln -sf $LOG_NAME $TARGET_DIR/build.log  
    $BIN_DIR/build_all.sh ${@:2} 2>&1 | tee $LOG_NAME
elif [ "$ARG1" == "terraform" ]; then
    if [ "$ARG2" == "plan" ]; then
        $BIN_DIR/terraform_plan.sh ${@:3}
    elif [ "$ARG2" == "apply" ]; then
        acquire_build_lock "terraform-apply"
        $BIN_DIR/terraform_apply.sh ${@:3}
    elif [ "$ARG2" == "destroy" ]; then
        acquire_build_lock "terraform-destroy"
        $BIN_DIR/terraform_destroy.sh ${@:3}  
    else 
        echo "Unknown command: $ARG1 $ARG2"
    fi 

elif [ "$ARG1" == "frm" ]; then # From Resource Manager
    . $BIN_DIR/shared_bash_function.sh
    export CALLED_BY_TERRAFORM="TRUE"      

    if [ "$ARG2" == "before_terraform" ]; then
        export LOG_NAME=$TARGET_DIR/frm_before_terraform.log
        $BIN_DIR/build_all.sh --before_terraform | tee $LOG_NAME
        exit_on_error "build_all.sh --before_terraform"
    fi    
    . shared_infra_as_code.sh
    . ./starter.sh env -silent -terraform || exit $?
    resource_manager_variables_json

elif [ "$ARG1" == "start" ]; then
    acquire_build_lock "start"
    $BIN_DIR/start_stop.sh start $ARG1 $ARG2
elif [ "$ARG1" == "stop" ]; then
    acquire_build_lock "stop"
    $BIN_DIR/start_stop.sh start $ARG1 $ARG2
elif [ "$ARG1" == "generate" ]; then
    if [ "$ARG2" == "auth_token" ]; then
        $BIN_DIR/gen_auth_token.sh
    else 
        echo "Unknown command: $ARG1 $ARG2"
    fi    
elif [ "$ARG1" == "deploy" ]; then
    acquire_build_lock "deploy"
    if [ "$ARG2" == "compute" ]; then
        git_commit_before_build || exit 1
        $BIN_DIR/deploy_compute.sh
    elif [ "$ARG2" == "bastion" ]; then
        git_commit_before_build || exit 1
        $BIN_DIR/deploy_bastion.sh
    else 
        echo "Unknown command: $ARG1 $ARG2"
        exit 1
    fi    
elif [ "$ARG1" == "metadata" ]; then
    if [ "$#" -ne 2 ] || { [ "$ARG2" != export_from_db ] && [ "$ARG2" != import_in_db ]; }; then
        echo 'Usage: ./starter.sh metadata {export_from_db|import_in_db}' >&2
        exit 1
    fi
    metadata_operation=$ARG2
    . "$PROJECT_DIR/starter.sh" env -silent || exit $?
    catalog_metadata "$metadata_operation" || exit $?
elif [ "$ARG1" == "unlock" ]; then
    build_lock_unlock_stale || exit 1
elif [ "$ARG1" == "env" ]; then
    # Check if sourced or not
    (return 0 2>/dev/null) && SOURCED=1 || SOURCED=0
    if [ "$SOURCED" == "1" ]; then
        . $BIN_DIR/auto_env.sh ${@:2}
        return
    else
        bash --rcfile $BIN_DIR/auto_env.sh ${@:2}
    fi
elif [ "$ARG1" == "upgrade" ]; then
    $BIN_DIR/upgrade.sh 
elif [ "$ARG1" == "network" ]; then
    . ./starter.sh env
    title "Network OCID"
    get_id_from_tfstate "vcn_ocid" "starter_vcn"
    get_id_from_tfstate "web_subnet_ocid" "starter_web_subnet" 
    get_id_from_tfstate "app_subnet_ocid" "starter_app_subnet" 
    get_id_from_tfstate "db_subnet_ocid" "starter_db_subnet"     
else 
    echo "Unknown command: $ARG1"
    exit 1
fi

now_epoch=$(date +%s)
elapsed=$((now_epoch - START_EPOCH))
echo "Elapsed time: ${elapsed} secs"

# Return the exit code 
exit ${PIPESTATUS[0]}
