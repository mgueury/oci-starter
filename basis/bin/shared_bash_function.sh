#### Common functions shared with bastion and compute 

if [ "$BIN_DIR" == "" ]; then
    BIN_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
fi   
if [ -f $BIN_DIR/compute/shared_compute.sh ]; then
    . $BIN_DIR/compute/shared_compute.sh
else
    echo "Error: $BIN_DIR/compute/shared_compute.sh not found"
    exit 1;
fi   

#### Commmon functions

# -- catalog_metadata --------------------------------------------------------
# Transfer catalog definitions without running database or application builds.
# Explicit imports replace metadata; automatic deployment keeps manual descriptions.
catalog_metadata() {
    local operation="${1:-}" mode="${2:-explicit}"
    case "$operation" in
        import_in_db|export_from_db) ;;
        *) echo 'Usage: ./starter.sh metadata {export_from_db|import_in_db}' >&2; return 1 ;;
    esac
    if [ "$operation" = import_in_db ] && [ ! -d "$PROJECT_DIR/metadata" ]; then
        [ "$mode" = automatic ] && return 0
        echo "Metadata directory not found: $PROJECT_DIR/metadata" >&2
        return 1
    fi
    local catalog_app catalog_host catalog_transport catalog_ready
    local catalog_key_path="${TF_VAR_ssh_private_path:-}"
    local catalog_options=(-o BatchMode=yes -o StrictHostKeyChecking=yes)
    local catalog_import_options=()
    [[ "$catalog_key_path" == "" ]] || catalog_options+=(-i "$catalog_key_path")
    [ "$mode" != automatic ] || catalog_import_options+=(--preserve-manual-description)
    catalog_app=$(basename "$PROJECT_DIR")
    if ! [[ "$catalog_app" =~ ^[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
        echo 'Metadata project directory must be a lowercase catalog application name.' >&2
        return 1
    fi
    if [ -L "$PROJECT_DIR/metadata" ] || { [ -d "$PROJECT_DIR/metadata" ] && [[ "$(find "$PROJECT_DIR/metadata" -type l -print -quit)" != "" ]]; }; then
        echo 'Refusing symlinked metadata.' >&2
        return 1
    fi
    if is_local_bastion; then
        if [ ! -f /u01/apps/catalog/catalog.sh ]; then
            [ "$mode" = automatic ] && return 0
            echo 'Catalog CLI not present on the bastion.' >&2
            return 1
        fi
        /u01/apps/catalog/catalog.sh metadata "$operation" "${catalog_import_options[@]}" "$PROJECT_DIR"
        return $?
    fi
    [[ "${BASTION_IP:-}" != "" ]] || { echo 'Bastion address is not configured.' >&2; return 1; }
    catalog_host="${TF_VAR_bastion_user:-opc}@$BASTION_IP"
    catalog_ready=$(ssh "${catalog_options[@]}" "$catalog_host" 'if [ -f /u01/apps/catalog/catalog.sh ]; then printf catalog-ready; fi') || return $?
    if [ "$catalog_ready" != catalog-ready ]; then
        [ "$mode" != automatic ] || { echo 'Catalog CLI not present; skipping metadata import.'; return 0; }
        echo 'Catalog CLI not present on the bastion.' >&2
        return 1
    fi
    command -v rsync >/dev/null || { echo 'Install rsync to synchronize catalog metadata.' >&2; return 1; }
    # This per-account, per-project directory is separate from database staging.
    ssh "${catalog_options[@]}" "$catalog_host" "set -e; umask 077; for path in \"\$HOME/catalog-metadata\" \"\$HOME/catalog-metadata/$catalog_app\" \"\$HOME/catalog-metadata/$catalog_app/metadata\"; do
    if test -L \"\$path\"; then
        exit 1
    fi
    mkdir -p \"\$path\"
done" || return $?
    printf -v catalog_transport 'ssh -o BatchMode=yes -o StrictHostKeyChecking=yes'
    if [[ "$catalog_key_path" != "" ]]; then
        printf -v catalog_transport '%s -i %q' "$catalog_transport" "$catalog_key_path"
    fi
    if [ "$operation" = import_in_db ]; then
        rsync -a --delete -e "$catalog_transport" "$PROJECT_DIR/metadata/" "$catalog_host:catalog-metadata/$catalog_app/metadata/" || return $?
    fi
    ssh "${catalog_options[@]}" "$catalog_host" "/u01/apps/catalog/catalog.sh metadata $operation ${catalog_import_options[*]} \"\$HOME/catalog-metadata/$catalog_app\"" || return $?
    if [ "$operation" = export_from_db ]; then
        # Keep unrelated local assets and generation ownership; the manifest selects active assets.
        rsync -a -e "$catalog_transport" "$catalog_host:catalog-metadata/$catalog_app/metadata/" "$PROJECT_DIR/metadata/" || return $?
    fi
}

# -- deploy_catalog_metadata -------------------------------------------------
deploy_catalog_metadata() {
    catalog_metadata import_in_db automatic
}

# -- app_name_list_build -----------------------------------------------------
# Used in for loop for APP_NAME
app_name_list_build() {
    ls -d $PROJECT_DIR/src/app/*/build.sh | sort -g | sed "s#.*src/app/##g" | sed "s#/build\.sh##"
}

# -- build_docker_function --------------------------------------------------
build_docker_function() {
    # See https://docs.oracle.com/en-us/iaas/Content/Functions/Tasks/functionscreatingfirst.htm
    # Build the function
    get_docker_prefix
    fn create context ${TF_VAR_region} --provider oracle
    fn use context ${TF_VAR_region}
    fn update context oracle.compartment-id ${TF_VAR_compartment_ocid}
    fn update context api-url https://functions.${TF_VAR_region}.oraclecloud.com
    fn update context registry ${DOCKER_PREFIX}
    # Set pipefail to get the error despite pipe to tee
    set -o pipefail
    fn build -v | tee $TARGET_DIR/fn_build.log
    exit_on_error "build_function - fn build"

    if grep --quiet "built successfully" $TARGET_DIR/fn_build.log; then
        fn bump
        export TF_VAR_fn_image=`grep "built successfully" $TARGET_DIR/fn_build.log | sed "s/Function //" | sed "s/ built successfully.//"`
        # Push the image to docker
        docker_login
        oci artifacts container repository create --compartment-id $TF_VAR_compartment_ocid --display-name ${TF_VAR_fn_image} 2>/dev/null
        docker push $TF_VAR_fn_image
        exit_on_error "build_function - docker push"
        # Store the image name and DB_URL in files
        echo $TF_VAR_fn_image > $TARGET_DIR/fn_image.txt
    else 
        echo "build_function - built successfully not found"
        exit 1
    fi 

    if [ "$CALLED_BY_TERRAFORM" == "" ]; then
        # First create the Function using terraform
        # Run env.sh to get function image 
        cd $PROJECT_DIR
        . starter.sh env 
        $BIN_DIR/terraform_apply.sh --auto-approve
        exit_on_error "build_function - terraform apply"
    fi
}


# -- build_archive_function --------------------------------------------------
build_archive_function() (
    # See https://docs.oracle.com/en-us/iaas/Content/Functions/Tasks/functions_creating-code-only.htm
    local language="${1:-python}"
    local source_dir="$SCRIPT_DIR"
    local architecture="${TF_VAR_cpu_architecture:-amd64}"
    local archive_root archive archive_size
    local build_python=python3

    if [ "$language" == "python" ]; then
        local candidate
        build_python=
        for candidate in python3 python python3.12; do
            if command -v "$candidate" >/dev/null 2>&1 &&
                "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 12))' 2>/dev/null; then
                build_python=$candidate
                break
            fi
        done
        if [ -z "$build_python" ]; then
            echo "Python 3.12+ is required to build a Python Function archive (checked python3, python, python3.12)" >&2
            return 1
        fi
        echo "Building Python Function with $build_python ($("$build_python" --version 2>&1))"
    fi

    mkdir -p "$TARGET_DIR" || return $?
    archive="$(cd "$TARGET_DIR" && pwd)/function.zip" || return $?
    archive_root=$(mktemp -d "${archive%.zip}_${APP_NAME:-app}.XXXXXX") || return $?
    trap 'rm -rf -- "$archive_root"' EXIT

    case "$language" in
        python)
            # Wheel compatibility must still match the deployed python312.ol9 runtime.
            local python_minor=12
            mkdir -p "$archive_root/function" || return $?
            cp -a "$source_dir/." "$archive_root/function/" || return $?
            rm -f "$archive_root/function/build.sh" || return $?
            if [ -f "$source_dir/requirements.txt" ]; then
                local build_version
                build_version=$("$build_python" -c 'import sys; print("{}.{}".format(*sys.version_info[:2]))') || return $?
                local pip_dir="$TARGET_DIR/function-build-python$build_version"
                if [ ! -x "$pip_dir/bin/python" ]; then
                    "$build_python" -m venv "$pip_dir" || return $?
                fi
                local pip_python="$pip_dir/bin/python"
                "$pip_python" -m pip install --disable-pip-version-check --upgrade pip || return $?
                local platform_arch
                case "$architecture" in
                    amd64) platform_arch=x86_64 ;;
                    arm64) platform_arch=aarch64 ;;
                    *) echo "Unsupported Function architecture: $architecture" >&2; return 1 ;;
                esac
                local platforms=() minor
                for minor in $(seq 34 -1 17); do
                    platforms+=(--platform "manylinux_2_${minor}_${platform_arch}")
                done
                platforms+=(--platform "manylinux2014_${platform_arch}")
                "$pip_python" -m pip download -r "$source_dir/requirements.txt" -d "$archive_root/wheels" \
                    --implementation cp --abi "cp3$python_minor" \
                    --only-binary=:all: --python-version "3.$python_minor" "${platforms[@]}" || return $?
                local wheels=("$archive_root/wheels/"*.whl)
                # Empty requirements produce no wheels; do not pass a literal glob to pip.
                if [ -f "${wheels[0]}" ]; then
                    "$pip_python" -m pip install "${wheels[@]}" -t "$archive_root/python" \
                        --no-index --no-deps --no-compile \
                        --implementation cp --abi "cp3$python_minor" \
                        --only-binary=:all: --python-version "3.$python_minor" "${platforms[@]}" || return $?
                fi
                rm -rf "$archive_root/wheels" || return $?
            fi
            ;;
        nodejs|nodjs)
            mkdir -p "$archive_root/function" || return $?
            cp -a "$source_dir/." "$archive_root/function/" || return $?
            rm -f "$archive_root/function/build.sh" || return $?
            if [ -f "$source_dir/package.json" ]; then
                cp "$source_dir/package.json" "$archive_root/" || return $?
                if [ -f "$source_dir/package-lock.json" ]; then
                    cp "$source_dir/package-lock.json" "$archive_root/" || return $?
                    (cd "$archive_root" && npm ci --omit=dev) || return $?
                else
                    (cd "$archive_root" && npm install --omit=dev) || return $?
                fi
                rm -f "$archive_root/package.json" "$archive_root/package-lock.json" || return $?
            elif [ -d "$archive_root/function/node_modules" ]; then
                mv "$archive_root/function/node_modules" "$archive_root/node_modules" || return $?
            fi
            rm -rf "$archive_root/function/node_modules" || return $?
            ;;
        java)
            local java_jar java_dir candidate
            if [ -n "${FUNCTION_JAR:-}" ]; then
                java_jar=$FUNCTION_JAR
                [[ "$java_jar" = /* ]] || java_jar="$source_dir/$java_jar"
            else
                java_dir=$source_dir
                if [ -f "$source_dir/pom.xml" ]; then
                    (cd "$source_dir" && mvn -q -DskipTests package) || return $?
                    java_dir="$source_dir/target"
                elif [ -f "$source_dir/gradlew" ]; then
                    (cd "$source_dir" && ./gradlew shadowJar) || return $?
                    java_dir="$source_dir/build/libs"
                elif [ -f "$source_dir/build.gradle" ] || [ -f "$source_dir/build.gradle.kts" ]; then
                    (cd "$source_dir" && gradle shadowJar) || return $?
                    java_dir="$source_dir/build/libs"
                fi
                shopt -s nullglob
                local java_jars=("$java_dir"/*.jar)
                shopt -u nullglob
                java_jar=
                for candidate in "${java_jars[@]}"; do
                    case "${candidate##*/}" in original-*|*-plain.jar|*-sources.jar|*-javadoc.jar) continue ;; esac
                    if [ -n "$java_jar" ]; then
                        echo "Multiple Java JARs found; set FUNCTION_JAR to the fat JAR" >&2
                        return 1
                    fi
                    java_jar=$candidate
                done
            fi
            if [ ! -f "$java_jar" ]; then
                echo "Java fat JAR not found; build one or set FUNCTION_JAR" >&2
                return 1
            fi
            cp "$java_jar" "$archive_root/" || return $?
            ;;
        go)
            case "$architecture" in
                amd64|arm64) ;;
                *) echo "Unsupported Function architecture: $architecture" >&2; return 1 ;;
            esac
            (cd "$source_dir" && CGO_ENABLED=0 GOOS=linux GOARCH="$architecture" go build -o "$archive_root/func" .) || return $?
            ;;
        *)
            echo "Unsupported Function language: $language" >&2
            return 1
            ;;
    esac

    if [ -d "$source_dir/resources" ]; then
        rm -rf "$archive_root/function/resources" || return $?
        cp -a "$source_dir/resources" "$archive_root/resources" || return $?
    fi

    rm -f "$archive" || return $?
    (cd "$archive_root" && zip -qr "$archive" .) || return $?

    archive_size=$(wc -c < "$archive") || return $?
    echo "Function archive: $archive ($archive_size bytes)"
    unzip -l "$archive" || return $?
    if (( archive_size > 250 * 1024 * 1024 )); then
        echo "Function archive exceeds OCI's 250 MB Object Storage limit" >&2
        return 1
    fi

    # Read this after the build in Terraform, rather than evaluating filesha256
    # during planning (the archive may not exist yet or may still be stale).
    "$build_python" - "$archive" "$TARGET_DIR/function-archive.json" <<'PY' || return $?
import hashlib
import json
import os
import sys

digest = hashlib.sha256()
with open(sys.argv[1], "rb") as archive:
    for chunk in iter(lambda: archive.read(1024 * 1024), b""):
        digest.update(chunk)
metadata = sys.argv[2]
with open(metadata + ".tmp", "w") as output:
    json.dump({"sha256": digest.hexdigest(), "path": os.path.abspath(sys.argv[1])}, output)
os.replace(metadata + ".tmp", metadata)
PY

    if [ -z "${CALLED_BY_TERRAFORM:-}" ]; then
        cd "$PROJECT_DIR" || return $?
        "$BIN_DIR/terraform_apply.sh" --auto-approve || return $?
    fi
)

# -- create_kubeconfig -------------------------------------------------------
# Create KUBECONFIG file
create_kubeconfig() {
    oci ce cluster create-kubeconfig --cluster-id $OKE_OCID --file $KUBECONFIG --region $TF_VAR_region --token-version 2.0.0  --kube-endpoint PUBLIC_ENDPOINT
    exit_on_error "create_kubeconfig - $OKE_OCID / $TF_VAR_region"
    chmod 600 $KUBECONFIG
}

# -- set_if_not_null ---------------------------------------------------------
set_if_not_null () {
    if [ "$2" != "" ] && [ "$2" != "null" ]; then
        auto_echo "$1=$RESULT"
        export $1="$RESULT"
    fi  
}

# -- get_attribute_from_tfstate ----------------------------------------------
get_attribute_from_tfstate () {
    RESULT=`jq -r '[.resources[] | select(.name=="'$2'") | .instances[0].attributes.'$3'][0]' $STATE_FILE`
    set_if_not_null $1 $RESULT
}

# -- get_id_from_tfstate -----------------------------------------------------
get_id_from_tfstate () {
    RESULT=`jq -r '.resources[] | select(.name=="'$2'") | select(.mode=="managed") | .instances[0].attributes.id' $STATE_FILE`
    set_if_not_null $1 $RESULT
}

# -- get_output_from_tfstate -------------------------------------------------
get_output_from_tfstate () {
    output=$1
    if [ "${!output}" != "" ]; then
        echo "XXXXXX get_output_from_tfstate $1=${!output}"
    else 
        RESULT=`jq -r '.outputs."'$2'".value' $STATE_FILE | sed "s/ //"`
        set_if_not_null $1 $RESULT
    fi
}

# -- append_tf_env -----------------------------------------------------------
# Append a line in tf_env.sh (typically used in before_build.sh to add custom variable to pass to bastion/compute/...)
append_tf_env() {
    echo "$1"
    echo "$1" >> $TARGET_DIR/tf_env.sh
}

# -- export_to_configmap -----------------------------------------------------
export_to_configmap() {
    # Convert tf_env.sh or tf_vars.sh to configmap
    # tf_env.sh  -> tf_env  -> tf-env-configmap         -> tf_env_configmap.yaml
    # tf_vars.sh -> tf_vars -> prefix-tf-vars-configmap -> tf_vars_configmap.yaml
    local sh_name=$1
    local base_name="${sh_name%.sh}"
    if [ "$sh_name" == "tf_vars.sh" ]; then
        local configmap_name="${TF_VAR_prefix}-${base_name//_/-}-configmap"
    else
        local configmap_name="${base_name//_/-}-configmap"
    fi
    local configmap_filename="${base_name}_configmap.yaml"    
    title "Configmap - ${configmap_name}"    
    echo "apiVersion: v1
kind: ConfigMap
metadata:
  name: ${configmap_name}
data:" > ${TARGET_OKE}/${configmap_filename}

    grep -v '^#' $TARGET_DIR/${sh_name} | grep '^export' | while read line; do
        VAR=$(echo $line | sed 's/export //')
        KEY=$(echo $VAR | cut -d= -f1)
        # Deployment credentials belong in Secrets/runtime files, never a ConfigMap.
        case "$(printf '%s' "$KEY" | tr '[:lower:]' '[:upper:]')" in
            *PASSWORD*|*TOKEN*|*PRIVATE_KEY*|*CLIENT_SECRET*|*COOKIE_SECRET*|*API_KEY*) continue ;;
        esac
        # Read already loaded values; do not evaluate generated shell source.
        [[ "$KEY" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
        VALUE="${!KEY}"
        VALUE=$(printf '%s' "$VALUE" | jq -Rs .) || exit 1
        printf '  %s: %s\n' "$KEY" "$VALUE" >> "${TARGET_OKE}/${configmap_filename}"
    done
    echo "${configmap_filename} created."
    kubectl apply -f ${TARGET_OKE}/${configmap_filename}
}

# -- terraform_common_contain ------------------------------------------------
# Check is the option '$1' is part of the TF_VAR_terraform_common
# If the app is not a terraform_common one, return 1==false
terraform_common_contain() {
    if [ "$TF_VAR_terraform_common" == "" ]; then
        return 1 
    fi  
    COMMON=,${TF_VAR_terraform_common},
    if [[ "$COMMON" == *",$1,"* ]]; then
        return 0
    else 
        return 1  
    fi
}


# Find the availability domain for a shape (ex: "VM.Standard.E2.1.Micro")
# ex: find_availabilty_domain_for_shape "VM.Standard.E2.1.Micro"
# find_availabilty_domain_for_shape() {
#   if [ "$TF_VAR_availability_domain_number" != "" ]; then
#     return 0
#   fi
#   echo "Searching for shape $1 in Availability Domains"  
#   i=1
#   for ad in `oci iam availability-domain list --compartment-id=$TF_VAR_tenancy_ocid | jq -r ".data[].name"` 
#   do
#     echo "Checking in $ad"
#     TEST=`oci compute shape list --compartment-id=$TF_VAR_compartment_ocid --availability-domain $ad | jq ".data[] | select( .shape==\"$1\" )"`
#     if [[ "$TEST" != "" ]]; then
#         echo "Found in $ad"
#         export TF_VAR_availability_domain_number=$i
#         return 0
#     fi
#     i=$((i+1))
#   done
#   echo "Error shape $1 not found" 
#   exit 1
# }

# # Guess the shape E6/E5/E4
# guess_available_shape() {
#   if [ -f $TARGET_DIR/shape.json ]; then  
#     export TF_VAR_instance_shape=`cat $TARGET_DIR/shape.json`
#     echo "Reading shape from $TARGET_DIR/shape.json ($TF_VAR_instance_shape)"
#   else
#     echo "Searching for compute shape..."  
#     i=1
#     for ad in `oci iam availability-domain list --compartment-id=$TF_VAR_tenancy_ocid | jq -r ".data[].name"` 
#     do
#         oci compute shape list --compartment-id=$TF_VAR_compartment_ocid --availability-domain $ad > $TARGET_DIR/shapes.json
#         for s in VM.Standard.E6.Flex VM.Standard.E5.Flex VM.Standard.E4.Flex; do
#         TEST=`cat $TARGET_DIR/shapes.json | jq ".data[] | select( .shape==\"$s\" )"`
#         if [[ "$TEST" != "" ]]; then
#             echo "Found Shape $s in $ad"
#             export TF_VAR_instance_shape=$s
#             echo $TF_VAR_instance_shape > $TARGET_DIR/shape.json
#             return 0
#         fi
#         done  
#         i=$((i+1))
#     done
#     error_exit "Error no shape not found" 
#   fi
# }

# -- get_user_details --------------------------------------------------------
# Get User Details (username and OCID)
get_user_details() {
    if [ "${OCI_CLI_AUTH:-}" = "instance_principal" ]; then return 0; fi
    if [ "$OCI_CLI_CLOUD_SHELL" == "True" ];  then
        if [ "$OCI_TENANCY" != "" ]; then 
            # Cloud Shell
            export TF_VAR_tenancy_ocid=$OCI_TENANCY
            export TF_VAR_region=$OCI_REGION
            # Good way to get the home_region is to get it via oci iam tenancy get --tenancy-id xxx -> home_region PREFIX (ex:FRA)
            # That needs then to be converted from prefix to name via the region list (->eu-frankfurt-1). See provider.tf.
            export TF_VAR_home_region=`echo $OCI_CS_HOST_OCID | sed "s/.*\.oc[0-9]*\.//" | sed "s/\..*//"`      
            if [[ "$OCI_CS_USER_OCID" == *"ocid1.saml2idp"* ]]; then
                # Ex: ocid1.saml2idp.oc1..aaaaaaaaexfmggau73773/user@domain.com -> oracleidentitycloudservice/user@domain.com
                # Split the string in 2 
                IFS='/' read -r -a array <<< "$OCI_CS_USER_OCID"
                IDP_NAME=`oci iam identity-provider get --identity-provider-id=${array[0]} | jq -r .data.name`
                IDP_NAME_LOWER=${IDP_NAME,,}
                export TF_VAR_username="$IDP_NAME_LOWER/${array[1]}"
            elif [[ "$OCI_CS_USER_OCID" == *"ocid1.user"* ]]; then
                export TF_VAR_current_user_ocid="$OCI_CS_USER_OCID"
            else 
                export TF_VAR_username=$OCI_CS_USER_OCID
            fi
        else 
            echo "Called From Resource Manager"
            export CALLED_BY_TERRAFORM="TRUE"
        fi
    elif [ -r "${OCI_CONFIG_FILE:-${OCI_CLI_CONFIG_FILE:-$HOME/.oci/config}}" ]; then
        local oci_config_file="${OCI_CONFIG_FILE:-${OCI_CLI_CONFIG_FILE:-$HOME/.oci/config}}"
        local oci_config_profile="${TF_VAR_config_file_profile:-${OCI_CONFIG_PROFILE:-${OCI_CLI_PROFILE:-${OCI_CONFIG_FILE_PROFILE:-DEFAULT}}}}"
        local profile_config
        profile_config="$(OCI_STARTER_PROFILE="$oci_config_profile" awk '
            /^[[:space:]]*\[[^]]+\]/ {
                if (selected) exit
                sub(/^[[:space:]]*\[/, "")
                sub(/\].*$/, "")
                selected = ($0 == ENVIRON["OCI_STARTER_PROFILE"])
                next
            }
            selected { print }
        ' "$oci_config_file")" || return 1
        export TF_VAR_current_user_ocid="$(sed -n -E 's/^[[:space:]]*user[[:space:]]*=[[:space:]]*//p' <<< "$profile_config" | head -1)"
        export TF_VAR_fingerprint="$(sed -n -E 's/^[[:space:]]*fingerprint[[:space:]]*=[[:space:]]*//p' <<< "$profile_config" | head -1)"
        export TF_VAR_private_key_path="$(sed -n -E 's/^[[:space:]]*key_file[[:space:]]*=[[:space:]]*//p' <<< "$profile_config" | head -1)"
        export TF_VAR_region="$(sed -n -E 's/^[[:space:]]*region[[:space:]]*=[[:space:]]*//p' <<< "$profile_config" | head -1)"
        export TF_VAR_tenancy_ocid="$(sed -n -E 's/^[[:space:]]*tenancy[[:space:]]*=[[:space:]]*//p' <<< "$profile_config" | head -1)"
        # Good way to get the home_region is to get it via oci iam tenancy get --tenancy-id xxx -> home_region PREFIX (ex:FRA)
        # That needs then to be converted from prefix to name via the region list (->eu-frankfurt-1). See provider.tf.
        # export TF_VAR_home_region=$TF_VAR_region
        # echo TF_VAR_current_user_ocid=$TF_VAR_current_user_ocid
        # echo TF_VAR_fingerprint=$TF_VAR_fingerprint
        # echo TF_VAR_private_key_path=$TF_VAR_private_key_path
    elif [ "$OCI_AUTH" == "ResourcePrincipal" ]; then
        # OCI DevOps use resource principal
        # XXX Missing a lot of other variable... 
        # OCI_RESOURCE_PRINCIPAL_RPST=xxx.xxxbase64xxx.xxxx
        export TF_VAR_tenancy_ocid=`echo "${OCI_RESOURCE_PRINCIPAL_RPST#*\.}" | sed "s/\..*//" | base64 -d | jq -r .tenant`
        export TF_VAR_region=$OCI_RESOURCE_PRINCIPAL_REGION
    fi

    # Find TF_VAR_username based on TF_VAR_current_user_ocid or the opposite
    # In this order, else this is not reentrant. "oci iam user list" require more privileges.  
    if [ "$TF_VAR_current_user_ocid" != "" ]; then
        export TF_VAR_username=`oci iam user get --user-id $TF_VAR_current_user_ocid | jq -r '.data.name'`
    elif [ "$TF_VAR_username" != "" ]; then
        export TF_VAR_current_user_ocid=`oci iam user list --name $TF_VAR_username | jq -r .data[0].id`
    fi  
    auto_echo TF_VAR_username=$TF_VAR_username
    auto_echo TF_VAR_current_user_ocid=$TF_VAR_current_user_ocid
}

# -- get_ui_url --------------------------------------------------------------
# Get the user interface URL
get_ui_url() {
    if [ "$TF_VAR_deploy_type" == "public_compute" ] || [ "$TF_VAR_deploy_type" == "private_compute" ] ; then
        if [ "$TF_VAR_dns_name" != "" ] && [ "$TF_VAR_tls" == "existing_ocid" ]; then
        # xx APEX ? xx
        export UI_URL=https://${TF_VAR_dns_name}/${TF_VAR_prefix}
        else 
        if [ "$TF_VAR_deploy_type" == "public_compute" ]; then
            export UI_URL=http://${COMPUTE_IP}
        else 
            export UI_URL=https://${APIGW_HOSTNAME}/${TF_VAR_prefix}
        fi    
        if [ "$TF_VAR_tls" != "" ] && [ "$TF_VAR_certificate_ocid" != "" ]; then
            export UI_HTTP=$UI_URL
            if [ "$TF_VAR_deploy_type" == "public_compute" ]; then
                export UI_URL=https://${TF_VAR_dns_name}
            else 
                export UI_URL=https://${TF_VAR_dns_name}/${TF_VAR_prefix}
            fi    
        fi
        fi  
    elif [ "$TF_VAR_deploy_type" == "instance_pool" ]; then
        export UI_URL=http://${INSTANCE_POOL_LB_IP}
        if [ "$TF_VAR_tls" != "" ] && [ "$TF_VAR_certificate_ocid" != "" ]; then
        export UI_HTTP=$UI_URL
        export UI_URL=https://${TF_VAR_dns_name}
        fi
    elif [ "$TF_VAR_deploy_type" == "kubernetes" ]; then
        if [ ! -f $KUBECONFIG ]; then
        create_kubeconfig  
        fi 
        oke_get_gateway_ip
        export UI_URL=http://${TF_VAR_gateway_ip}/${TF_VAR_prefix}
        if [ "$TF_VAR_tls" != "" ] && [ "$TF_VAR_dns_name" != "" ]; then
        export UI_HTTP=$UI_URL
        export UI_URL=https://${TF_VAR_dns_name}/${TF_VAR_prefix}
        fi
    elif [ "$TF_VAR_deploy_type" == "function" ] || [ "$TF_VAR_deploy_type" == "container_instance" ] ||  [ "$TF_VAR_deploy_type" == "hosted_app" ]; then  
        export UI_URL=https://${APIGW_HOSTNAME}/${TF_VAR_prefix}
        if [ "$TF_VAR_tls" != "" ] && [ "$TF_VAR_certificate_ocid" != "" ]; then
        export UI_HTTP=$UI_URL
        export UI_URL=https://${TF_VAR_dns_name}/${TF_VAR_prefix}
        fi  
    fi
}

# -- detect_livelabs ---------------------------------------------------------
detect_livelabs() {
  if grep -q 'compartment_ocid="__TO_FILL__"' $PROJECT_DIR/terraform.tfvars; then
    # vnc_ocid still undefined ? 
    if [ "$TF_VAR_vcn_ocid" != "__TO_FILL__" ]; then
      # Variables already set
      return
    fi
    # In cloud shell ? 
    if [[ "$OCI_CLI_CLOUD_SHELL" == "" ]]; then
      return
    fi
    # Whoami user format ? 
    W=$(whoami)
    W=${W^^}
    if [[ $W =~ ^LL.*_U.* ]]; then
      echo "LiveLabs - Green Button - whoami format detected"
    else
      return
    fi
    export LIVELABS="true"
  fi  
}

# -- livelabs_green_button ---------------------------------------------------
livelabs_green_button() {
  # Lot of tests to be sure we are in an Green Button LiveLabs
  # compartment_ocid still undefined ? 
  detect_livelabs
  if [ "$LIVELABS" == "true" ]; then
    get_user_details
    # OCI User name format ? 
    if [[ $TF_VAR_username =~ ^LL.*-USER$ ]]; then
      echo "LiveLabs - Green Button - OCI User detected"
    else
      return
    fi

    export USER_BASE=`echo "${TF_VAR_username/-USER/}"` 
    echo USER_BASE=$USER_BASE

    export TF_VAR_compartment_ocid=`oci iam compartment list --compartment-id-in-subtree true --all | jq -c -r '.data[] | select(.name | contains("'$USER_BASE'")) | .id'`
    echo TF_VAR_compartment_ocid=$TF_VAR_compartment_ocid

    if [ "$TF_VAR_compartment_ocid" != "" ]; then
      sed -i "s&compartment_ocid=\"__TO_FILL__\"&compartment_ocid=\"$TF_VAR_compartment_ocid\"&" $PROJECT_DIR/terraform.tfvars
      echo "TF_VAR_compartment_ocid stored in terraform.tfvars"
    fi  

    export TF_VAR_vcn_ocid=`oci network vcn list --compartment-id $TF_VAR_compartment_ocid | jq -c -r '.data[].id'`
    echo TF_VAR_vcn_ocid=$TF_VAR_vcn_ocid  
    if [ "$TF_VAR_vcn_ocid" != "" ]; then
      sed -i "s&vcn_ocid=\"__TO_FILL__\"&vcn_ocid=\"$TF_VAR_vcn_ocid\"&" $PROJECT_DIR/terraform.tfvars
      echo "TF_VAR_vcn_ocid stored in terraform.tfvars"
    fi  

    export TF_VAR_subnet_ocid=`oci network subnet list --compartment-id $TF_VAR_compartment_ocid | jq -c -r '.data[].id'`
    echo TF_VAR_subnet_ocid=$TF_VAR_subnet_ocid  
    if [ "$TF_VAR_subnet_ocid" != "" ]; then
      sed -i "s&web_subnet_ocid=\"__TO_FILL__\"&web_subnet_ocid=\"$TF_VAR_subnet_ocid\"&" $PROJECT_DIR/terraform.tfvars
      sed -i "s&app_subnet_ocid=\"__TO_FILL__\"&app_subnet_ocid=\"$TF_VAR_subnet_ocid\"&" $PROJECT_DIR/terraform.tfvars
      sed -i "s&db_subnet_ocid=\"__TO_FILL__\"&db_subnet_ocid=\"$TF_VAR_subnet_ocid\"&" $PROJECT_DIR/terraform.tfvars
      echo "TF_VAR_subnet_ocid stored in terraform.tfvars"
      # Set the real variables such that the first "build" works too.
      export TF_VAR_web_subnet_ocid=$TF_VAR_subnet_ocid
      export TF_VAR_app_subnet_ocid=$TF_VAR_subnet_ocid
      export TF_VAR_db_subnet_ocid=$TF_VAR_subnet_ocid
    fi  
    sed -i "s&license_model=\"__TO_FILL__\"&license_model=\"LICENSE_INCLUDED\"&" $PROJECT_DIR/terraform.tfvars
    
    # LiveLabs support only E4 Shapes
    sed -i '/compartment_ocid=/a\instance_shape="VM.Standard.E4.Flex"' $PROJECT_DIR/terraform.tfvars
    export TF_VAR_instance_shape=VM.Standard.E4.Flex
  fi
}

# -- lunalab -----------------------------------------------------------------
lunalab() {
  if [ "$USER" == "luna.user" ]; then  
     export SUPPRESS_LABEL_WARNING=True  
     if grep -q 'compartment_ocid="__TO_FILL__"' $PROJECT_DIR/terraform.tfvars; then    
      echo "LunaLab - Luna User detected"
      export TF_VAR_compartment_ocid=$OCI_COMPARTMENT_OCID
      sed -i "s&compartment_ocid=\"__TO_FILL__\"&compartment_ocid=\"$TF_VAR_compartment_ocid\"&" $PROJECT_DIR/terraform.tfvars     
      export TF_VAR_instance_shape="VM.Standard.E5.Flex"
      sed -i '/compartment_ocid=/a\instance_shape="VM.Standard.E5.Flex"' $PROJECT_DIR/terraform.tfvars     
      export TF_VAR_no_policy="true"      
      sed -i '/compartment_ocid=/a\no_policy="true"' $PROJECT_DIR/terraform.tfvars
    fi    
  fi 
}

# -- create_deployment_in_apigw ----------------------------------------------
create_deployment_in_apigw() {
# Publish the API with an API Deployment to API Gateway
  if [ "$APIGW_DEPLOYMENT_OCID" != "" ]; then
   cat > $TARGET_DIR/api_deployment.json << EOF
{
  "loggingPolicies": {
    "accessLog": {
      "isEnabled": true
    },
    "executionLog": {
      "isEnabled": true,
      "logLevel": "string"
    }
  },  
  "routes": [
    {
      "path": "/app/{pathname*}",
      "methods": [ "ANY" ],
      "backend": {
        "type": "HTTP_BACKEND",
        "url": "$UI_URL/app/dept"
      }
    }
  ]
}
EOF
   oci api-gateway deployment create --compartment-id $TF_VAR_compartment_ocid --display-name "${TF_VAR_prefix}-apigw-deployment" --gateway-id $APIGW_DEPLOYMENT_OCID \
      --path-prefix "/${TF_VAR_prefix}" --specification file://$TARGET_DIR/api_deployment.json
  fi
}

# -- configure ---------------------------------------------------------------
configure() {
  if cat env.sh | grep -q "__TO_FILL__"; then
    echo Found these variables:
    cat env.sh | grep -q "__TO_FILL__"
    echo
    echo "Configure Mode"
    echo 
    echo 
    if [ "$1" != "--auto-approve" ]; then
      read -p "Do you want to proceed? (yes/no) " yn

      case $yn in 
        yes ) echo Configuring;;
      no ) echo Exiting...;
        exit;;
      * ) echo Invalid response;
        exit 1;;
      esac
    fi
  fi
} 

# -- java_get_version --------------------------------------------------------
java_get_version() {
  JAVA_VERSION=$(java -version 2>&1 | awk -F '"' '/version/ {print $2}')
  JAVA_VERSION_NUMBER=$(echo $JAVA_VERSION | awk -F '.' '{print $1}')
}

# -- java_home_exists --------------------------------------------------------
java_home_exists() {
  if [ -d /$1 ]; then
    export JAVA_HOME=$1
    export PATH=$JAVA_HOME/bin:$PATH
    java -version
    return 0 
  fi
  echo "Not Found $1"
  return 1
}

# -- java_check_exact_version ------------------------------------------------
java_check_exact_version() {
  java_get_version
  if [[ "$1" = "$JAVA_VERSION_NUMBER" ]]; then
    echo "Check Java Version OK: Request: $1 = Found: $JAVA_VERSION_NUMBER"
  else 
    echo "Check Java Version FAILED: Request: $1 != Found $JAVA_VERSION_NUMBER"
    exit 1
  fi
}

# -- java_find_version -------------------------------------------------------
java_find_version() {
  JAVA_REQUEST=$1
  java_get_version
  if [[ "$JAVA_VERSION_NUMBER" < "$JAVA_REQUEST" ]]; then
    echo "Java Version too small: Found $JAVA_VERSION_NUMBER < Request: $JAVA_REQUEST"
    echo "Trying to find version $1 in standard Java directory"
    if java_home_exists /usr/lib64/graalvm/graalvm-java$JAVA_REQUEST; then
       return;
    fi; 
    if java_home_exists /usr/java/jdk-$JAVA_REQUEST; then
       return;
    fi; 
    echo "Not found"
    exit 1
  else 
    echo "Check Java Version OK: Request: $JAVA_REQUEST <= Found: $JAVA_VERSION_NUMBER"
  fi
}

# -- get_certificate_validity ------------------------------------------------
# Get the validity of the certificate $TF_VAR_certificate_ocid
get_certificate_validity() {
  CERT_DATE_VALIDITY=`oci certs-mgmt certificate get --certificate-id $TF_VAR_certificate_ocid | jq -r '.data["current-version"].validity["time-of-validity-not-after"]'`
  CERT_VALIDITY_DAY=`echo $((($(date -d $CERT_DATE_VALIDITY +%s) - $(date +%s))/86400))`
  echo "Certificate valid until: $CERT_DATE_VALIDITY"
  echo "Days left: $CERT_VALIDITY_DAY"
}

# -- certificate_create_update -----------------------------------------------
# Create or Update with name $TF_VAR_dns_name with the certificate contained in $TF_VAR_certificate_dir
certificate_create_update() {
  echo "Creating or Updating certificate $TF_VAR_dns_name"
  CERT_CERT=$(cat $TF_VAR_certificate_dir/cert.pem)
  CERT_CHAIN=$(cat $TF_VAR_certificate_dir/chain.pem)
  CERT_PRIVKEY=$(cat $TF_VAR_certificate_dir/privkey.pem)
  if [ "$TF_VAR_certificate_ocid" == "" ]; then
    oci certs-mgmt certificate create-by-importing-config --compartment-id=$TF_VAR_compartment_ocid  --name=$TF_VAR_dns_name --cert-chain-pem="$CERT_CHAIN" --certificate-pem="$CERT_CERT"  --private-key-pem="$CERT_PRIVKEY" --wait-for-state ACTIVE --wait-for-state FAILED
  else
    oci certs-mgmt certificate update-certificate-by-importing-config-details --certificate-id=$TF_VAR_certificate_ocid --cert-chain-pem="$CERT_CHAIN" --certificate-pem="$CERT_CERT"  --private-key-pem="$CERT_PRIVKEY" --wait-for-state ACTIVE --wait-for-state FAILED
  fi
  exit_on_error "oci certs-mgmt"
  TF_VAR_certificate_ocid=`oci certs-mgmt certificate list --all --compartment-id $TF_VAR_compartment_ocid --name $TF_VAR_dns_name | jq -r .data.items[0].id`
}

# -- certificate_dns01_create ------------------------------------------------
# Create a new certificate with DNS01
certificate_dns01_create () {
  $BIN_DIR/tls_dns01_create.sh 
  exit_on_error "certificate_dns01_create"
  export TF_VAR_certificate_dir=$PROJECT_DIR/src/tls/$TF_VAR_dns_name  
}

# -- certificate_dir_before_terraform ----------------------------------------
certificate_dir_before_terraform() {
  if [ "$TF_VAR_dns_name" == "" ]; then
    echo "ERROR: certificate_dir_before_terraform: TF_VAR_dns_name not defined"
    exit 1
  fi
  if [ -d $PROJECT_DIR/src/tls/$TF_VAR_dns_name ]; then
    export TF_VAR_certificate_dir=$PROJECT_DIR/src/tls/$TF_VAR_dns_name
    echo Using existing TF_VAR_certificate_dir=$TF_VAR_certificate_dir
  elif [ "$TF_VAR_certificate_dir" != "" ]; then
    # Check if the directory exists
    if [ -d $TF_VAR_certificate_dir ]; then
      echo Using existing TF_VAR_certificate_dir=$TF_VAR_certificate_dir
    else
      echo "ERROR: TF_VAR_certificate_dir directory does not exist ( $TF_VAR_certificate_dir )"
      exit 1
    fi
  elif [ "$TF_VAR_tls" == "new_dns_01" ]; then
    # If there is already a TF_VAR_certificate_ocid, check if it is still valid
    if [ "$TF_VAR_certificate_ocid" != "" ]; then
      get_certificate_validity
      if [ "$CERT_VALIDITY_DAY" -lt "0" ]; then
        echo "Certificate $TF_VAR_certificate_ocid expired. Need to renew it."
      fi
      certificate_dns01_create 
      certificate_create_update
    else
      certificate_dns01_create 
    fi
  fi

  if [ "$TF_VAR_deploy_type" == "public_compute" ] || [ "$TF_VAR_deploy_type" == "private_compute" ]; then
    if [ -d target/compute/certificate ]; then
      echo "Certificate Directory exists already" 
    elif [ "$TF_VAR_certificate_dir" != "" ]; then
      mkdir -p target/compute/certificate
      cp $TF_VAR_certificate_dir/* target/compute/certificate/.
      cp src/tls/nginx_tls.conf target/compute/.
      file_replace_variables target/compute/nginx_tls.conf
    elif [ "$TF_VAR_tls" == "new_http_01" ]; then
      echo "New Certificate will be created after the deployment."      
    else 
      echo "ERROR: compute: certificate_dir_before_terraform: missing variables TF_VAR_certificate_dir"
      exit 1
    fi
  elif [ "$TF_VAR_deploy_type" == "kubernetes" ]; then
    if [ "$TF_VAR_tls" == "new_http_01" ]; then
      echo "New Certificate will be created after the deployment."      
    elif [ "$TF_VAR_certificate_dir" == "" ]; then
      echo "ERROR: kubernetes: certificate_dir_before_terraform: missing variables TF_VAR_certificate_dir"
      exit 1
    fi    
  elif [ "$TF_VAR_certificate_ocid" == "" ] && [ "$TF_VAR_certificate_dir" != "" ] ;  then
    certificate_create_update
  elif [ "$TF_VAR_certificate_ocid" != "" ]; then
    get_certificate_validity
    if [ "$CERT_VALIDITY_DAY" -lt "0" ]; then
      error_exit "Invalid Certificate $TF_VAR_certificate_ocid. Delete or renew the certificate."
    fi
  else 
    error_exit "certificate_dir_before_terraform: missing variables TF_VAR_certificate_ocid or TF_VAR_certificate_dir"
  fi  
}

# -- certificate_post_deploy -------------------------------------------------
# Certificate - Post Deploy
certificate_post_deploy() {
  if [ "$TF_VAR_tls" == "new_http_01" ]; then
    if [ "$TF_VAR_deploy_type" == "public_compute" ] || [ "$TF_VAR_deploy_type" == "private_compute" ]; then
      certificate_run_certbot_http_01
    elif [ "$TF_VAR_deploy_type" == "kubernetes" ]; then
      echo "Skip: TLS - Kubernetes - HTTP_01"
    fi
  elif [ "$TF_VAR_deploy_type" == "kubernetes"  ]; then
    # Set the TF_VAR_gateway_ip
    get_ui_url 
    $BIN_DIR/terraform_apply.sh --auto-approve -no-color
    exit_on_error "certificate_post_deploy - terraform apply"
  fi  
}

# -- certificate_run_certbot_http_01 -----------------------------------------
# Generate a certificate on compute
certificate_run_certbot_http_01()
{
  if [[ "$TF_VAR_certificate_email" == "" ]]; then
    error_exit "TF_VAR_certificate_email is not defined."
  fi   

  # Generate the certificate with Let'Encrypt on the COMPUTE
  scp_via_bastion src/tls opc@$COMPUTE_IP:/home/opc/.
  ssh -o StrictHostKeyChecking=no -oProxyCommand="$BASTION_PROXY_COMMAND" opc@$COMPUTE_IP "export TF_VAR_dns_name=\"$TF_VAR_dns_name\";export TF_VAR_certificate_email=\"$TF_VAR_certificate_email\"; bash tls/certbot_http_01.sh 2>&1 | tee -a tls/certbot_http_01.log"
  scp_via_bastion opc@$COMPUTE_IP:tls/certificate target/.
  export TF_VAR_certificate_dir=$PROJECT_DIR/target/certificate/$TF_VAR_dns_name
}

# -- scp_via_bastion ---------------------------------------------------------
# SCP via Bastion
# $1: source
# $2: destination
function scp_via_bastion() {
  eval "$(ssh-agent -s)"
  ssh-add "$TF_VAR_ssh_private_path"

  echo "scp_via_bastion"

  local src="$1"
  local dst="$2"
  local i=0
  echo "src=$src"
  echo "dst=$dst"

  # Determine which side is remote
  if [[ "$dst" == opc@* ]]; then
    remote="${dst%%:*}"
  else
    remote="${src%%:*}"
  fi

  while true; do
    # Try rsync first
    echo rsync -av -e "ssh -o StrictHostKeyChecking=no -oProxyCommand=\"$BASTION_PROXY_COMMAND\"" $src $dst
    ls 
    if rsync -av -e "ssh -o StrictHostKeyChecking=no -oProxyCommand=\"$BASTION_PROXY_COMMAND\"" $src $dst
    then
      echo "Success - rsync - scp_via_bastion"
      break
    fi

    # rsync failed; try installing it on the remote host
    ssh -o StrictHostKeyChecking=no -oProxyCommand="$BASTION_PROXY_COMMAND" "$remote" "sudo dnf install -y rsync" || true

    # Retry rsync
    if rsync -av -e "ssh -o StrictHostKeyChecking=no -oProxyCommand=\"$BASTION_PROXY_COMMAND\"" $src $dst
    then
      echo "Success - rsync - scp_via_bastion"
      break
    fi

    # Fall back to scp
    if scp -r -o StrictHostKeyChecking=no -oProxyCommand="$BASTION_PROXY_COMMAND" $src $dst
    then
      echo "Success - scp - scp_via_bastion"
      break
    fi

    if [ "$i" -ge 5 ]; then
      echo "ERROR: scp_via_bastion: Maximum number of retries (5). Ending."
      error_exit
    fi

    sleep 5
    i=$((i + 1))
  done
}

# done.txt
FILE_DONE=$TARGET_DIR/done.txt
# -- append_done -------------------------------------------------------------
append_done() {
  echo "$1" >> $FILE_DONE
}

# -- build_deploy_apps -------------------------------------------------------
build_deploy_apps() {
    # Project hooks must run even when this project inherits Terraform state
    # from terraform_common and has no local target/terraform.tfstate.
    if [ -f "$PROJECT_DIR/src/after_auto_env.sh" ]; then
        . "$PROJECT_DIR/src/after_auto_env.sh"
    fi
    local on_bastion=false database_prepared=false
    if is_local_bastion; then
        on_bastion=true
        export IS_BASTION=true
    fi
    # Migrate the schema before starting new application containers in either mode.
    if [ "$TF_VAR_deploy_type" = kubernetes ] && [ -d "$PROJECT_DIR/src/app/db" ] && { [ "$TF_VAR_build_host" != bastion ] || [ "$on_bastion" = true ]; }; then
        title "Prepare application database"
        "$BIN_DIR/deploy_bastion.sh" || return 1
        database_prepared=true
    fi
    if [ "$TF_VAR_deploy_type" = kubernetes ]; then export_to_configmap tf_vars.sh || return 1; fi
    if [ "$TF_VAR_build_host" != bastion ] || [ "$on_bastion" = true ]; then
        for APP_NAME in $(app_name_list_build); do
            src/app/$APP_NAME/build.sh || return $?
        done
    fi
    if { [ -d src/app/db ] || [ "$TF_VAR_deploy_type" = public_compute ]; } && [ "$database_prepared" != true ]; then
        "$BIN_DIR/deploy_bastion.sh" || return $?
    fi
    if [ "$on_bastion" = true ] && [ "$TF_VAR_deploy_type" = kubernetes ]; then
        for APP_NAME in $(app_name_list_build); do
            kubectl rollout status deployment -l "app=${TF_VAR_prefix}-${APP_NAME}" --timeout=300s || return $?
        done
    fi

    # Deploy
    title "Deploy $TF_VAR_deploy_type"
    if [ "$TF_VAR_deploy_type" == "public_compute" ]; then
        echo "Skipping. Done via Deploy Bastion."
    elif [ "$TF_VAR_deploy_type" == "private_compute" ] || [ "$TF_VAR_deploy_type" == "instance_pool" ]; then
        $BIN_DIR/deploy_compute.sh
        exit_on_error "Deploy $TF_VAR_deploy_type"
    elif [ "$TF_VAR_deploy_type" == "container_instance" ]; then
        $BIN_DIR/deploy_ci.sh
        exit_on_error "Deploy $TF_VAR_deploy_type"
    fi
}
