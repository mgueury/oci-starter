#!/usr/bin/env bash
if [ "$PROJECT_DIR" = "" ]; then
    echo "Error: PROJECT_DIR not set. Please use starter.sh."
    exit 1
fi

if [ "${1:-}" = --json ]; then
    config_mode=json
else
    config_mode=terminal
fi

if [ "$config_mode" != terminal ]; then
    if ! command -v jq >/dev/null; then
        echo "Unix command jq not found. Please install it." >&2
        return 1
    fi
    config_questions=()
    declare -A config_seen=()
fi

# In report mode record the question and skip its interactive input block.
config_ask() {
    local key="$1" input="TF_VAR_$1"
    [ "${!input}" = "__TO_FILL__" ] || return 1
    config_prompt="$2"
    if [ "$config_mode" = terminal ]; then
        return 0
    fi

    config_questions+=("$key" "$config_prompt" "${3:-}")
    config_seen["$key"]=true
    return 1
}

if [ "$config_mode" != terminal ] || has_to_fill_variables; then
    if [ "$config_mode" = terminal ]; then
        title "CONFIG.SH"
    fi

    accept_request() {
        if [ "$ACCEPT_ALL" == "TRUE" ]; then
        return 0;
        fi
        echo "$config_prompt"
        echo ""  
        read -r -p "Please confirm. [Yes/No] " response || return 1
        case "$response" in
            [aA][lL][lL])
                export ACCEPT_ALL="TRUE"
                return 0
                ;;
            [yY][eE][sS]|[yY]) 
                return 0
                ;;
            *)
                echo "Skipping $1"
                return 1 
        esac
    }

    store_terraform_tfvars() {
        echo "$1=$2"            
        sed -i "s&$1=\"__TO_FILL__\"&$1=\"$2\"&" $PROJECT_DIR/terraform.tfvars              
        echo "$1 stored in terraform.tfvars"            
        echo       
    }

    comment_terraform_tfvars() {
        sed -i "s&$1=\"__TO_FILL__\"&# $1=\"__TO_FILL__\"&" "$PROJECT_DIR/terraform.tfvars" || return 1
        echo "$1 commented in terraform.tfvars"            
        echo       
    }

    read_ocid() {
        local variable="$1" key="${1#TF_VAR_}" input
        if config_ask "$key" "Enter your $2 OCID (format $3...)" "{\"format\":\"$3...\"}"; then
            title "Config - $2 OCID"
            while [ "${!variable}" = "__TO_FILL__" ]; do
                read -r -p "$config_prompt: " input || return 1
                if [[ "$input" == "$3"* ]]; then
                    export "$variable=$input"
                    store_terraform_tfvars "$key" "$input"
                else
                    echo "Wrong format $input"
                    echo
                fi
            done
        fi
    }
    # Livelabs Green Button (Autodetect compartment/vcn/subnet)
    livelabs_green_button >&2 || return 1
    
    # LunaLab (Autodetect compartment)
    lunalab >&2 || return 1

    # PREFIX
    if config_ask prefix "Use the default resource prefix starter?" \
        '{"choices":["default","custom"]}'; then
        DEFAULT_PREFIX=starter
        title "Prefix"
        echo "Each resource name will start the same prefix."
        echo "Ex: prefix: $DEFAULT_PREFIX -> $DEFAULT_PREFIX-instance, $DEFAULT_PREFIX-db, ..."
    
        if accept_request; then
            export TF_VAR_prefix=$DEFAULT_PREFIX
        else
            while [ "$TF_VAR_prefix" == "__TO_FILL__" ]; do    
                echo
                echo "Rule: Maximum 8 characters, only lowercase or numbers. No UPPERCASE or special characters. Ex: starter"  
                read -r -p "Enter your prefix: " response || return 1
                # Check if the length is 8 characters or less
                if [[ ${#response} -le 8 ]]; then
                    # Check if the variable contains only lowercase letters and numbers
                    if [[ "${response}" =~ ^[a-z0-9]+$ ]]; then
                        export TF_VAR_prefix=$response
                        echo "OK: The prefix meets all the requirements."
                    else
                        echo "ERROR: The prefix should contain only lowercase characters and numbers."
                    fi
                else
                    echo "ERROR: Maximum 8 characters."
                fi
            done         
        fi 
        store_terraform_tfvars prefix $TF_VAR_prefix
    fi

    # DB_PASSWORD
    if config_ask db_password "Generate a database password?" \
        '{"choices":["generate","use_local"],"sensitive":true}'; then
        title "Config - Database Password"
        if accept_request; then
            echo "Generating password for the database"
            export TF_VAR_db_password=`python3 $BIN_DIR/gen_password.py`
        else
            echo
            echo "Rule: Minimum 12 characters, 2 in lowercase, 2 in uppercase, 2 numbers, 2 special characters. Ex: LiveLab__12345"  
            echo "To avoid issues: for special characters use only ['#', '_', '-']"
            read -r -p "Enter your database password: " TF_VAR_db_password || return 1
            echo TF_VAR_db_password=$TF_VAR_db_password
            if [[ "${TF_VAR_db_password}" =~ ^.{12,}$ ]]; then
                # Check for length
                echo TF_VAR_db_password=$TF_VAR_db_password
                if [[ "${TF_VAR_db_password}" =~ (.*[A-Z].*[A-Z]) ]]; then
                    # Check for uppercase letters
                    if [[ "${TF_VAR_db_password}" =~ (.*[a-z].*[a-z]) ]]; then
                        # Check for lowercase letters
                        if [[ "${TF_VAR_db_password}" =~ (.*[-_#].*[-_#]) ]]; then
                        # Check for special characters
                            if [[ "${TF_VAR_db_password}" =~ (.*[0-9].*[0-9]) ]]; then
                                # Check for numbers
                                echo "The password meets all the requirements."
                            else
                                error_exit "The password does not contain enough numbers."
                            fi
                        else
                            error_exit "The password does not contain enough special characters."
                        fi
                    else
                        error_exit "The password does not contain enough lowercase letters."
                    fi
                else
                    error_exit "The password does not contain enough uppercase letters."
                fi
            else
                error_exit "The password is too short."
            fi        
        fi 
        store_terraform_tfvars db_password $TF_VAR_db_password
    fi

    # AUTH_TOKEN
    if config_ask auth_token "Generate an OCI auth token?" \
        '{"choices":["generate","use_local"],"sensitive":true}'; then
        title "Config - Authentication Token"
        if accept_request; then
            echo "Generating OCI Auth token"
            . $BIN_DIR/gen_auth_token.sh
        else 
            read -r -p "Enter your OCI Auth token (TF_VAR_auth_token) " TF_VAR_auth_token || return 1
            store_terraform_tfvars auth_token $TF_VAR_auth_token
        fi      
    fi

    # YOUR_PUBLIC_SSH_KEY
    if config_ask your_public_ssh_key "Generate a new SSH key during the build?" \
        '{"choices":["generate","use_existing"]}'; then
        title "Config - Your Public SSH Key"
        if accept_request; then
            echo "A new SSH key will be generated during the build."
            comment_terraform_tfvars your_public_ssh_key || return 1
            unset TF_VAR_your_public_ssh_key
        else 
            read -r -p "Enter your public SSH key: " TF_VAR_your_public_ssh_key || return 1
            store_terraform_tfvars your_public_ssh_key $TF_VAR_your_public_ssh_key
        fi      
    fi

    # PUBLIC_IP_FILTERS
    if config_ask public_ip_filters "Which IP ranges should be allowed to access the app?" \
        '{"choices":["my_ip","custom_cidr","all_internet"],"format":"JSON array of CIDRs"}'; then
        title "Config - Public IP Filter"
        echo "The setup will include an Internet Gateway that allows HTTP and HTTPS traffic on ports 80 and 443 from the internet."
        echo "$config_prompt"
        echo "[1] all the machines on the internet -> 0.0.0.0/0"
        echo "[2] just my laptop"
        echo "[3] other"
        read -rp "Choose an option [1-3]: " choice || return 1

        case "$choice" in
            1)
                export TF_VAR_public_ip_filters="[\"0.0.0.0/0\"]"
                ;;
            2)
                echo ""
                echo "Open a browser and find your public IP address using a site like:"
                echo "  https://ifconfig.me"
                echo "  https://whatismyipaddress.com"
                echo ""

                read -rp "Enter your public IP address: " USER_IP || return 1
                export TF_VAR_public_ip_filters="[\"${USER_IP}/32\"]"
                ;;
            3)
                read -rp "Enter the IP range (example: 192.168.1.0/24): " IP_RANGE || return 1
                export TF_VAR_public_ip_filters="[\"${IP_RANGE}\"]"
                ;;
            *)
                echo "Invalid option."
                exit 1
                ;;
        esac

        echo "TF_VAR_public_ip_filters=${TF_VAR_public_ip_filters}"
        replace_or_insert_in_terraform_tfvars public_ip_filters "$TF_VAR_public_ip_filters" || return 1
    fi


    # LICENSE_MODEL
    if config_ask license_model "Which license model should the build use? Choose BRING_YOUR_OWN_LICENSE or LICENSE_INCLUDED." \
        '{"choices":["BRING_YOUR_OWN_LICENSE","LICENSE_INCLUDED"]}'; then
        title "Config - License Model"  
        echo "License Model (TF_VAR_license_model): BRING_YOUR_OWN_LICENSE or LICENSE_INCLUDED"
        while [ "$TF_VAR_license_model" == "__TO_FILL__" ]; do
            read -r -p "$config_prompt " response || return 1
            if [[ $response == "BRING_YOUR_OWN_LICENSE" ]] || [[ $response == "LICENSE_INCLUDED" ]] ; then
                export TF_VAR_license_model=$response
                store_terraform_tfvars license_model $response
            else
                echo "Wrong value $response"
                echo            
            fi
        done     
    fi

    # OIC_APPID
    if config_ask oic_appid "Enter the Oracle Integration confidential app ID" \
        '{"format":"Ends with _APPID"}'; then
        title "Config - Oracle Integration Confidential App ID"    
        read -r -p "$config_prompt: " TF_VAR_oic_appid || return 1
        if [[ "${TF_VAR_oic_appid}" =~ ^.*_APPID$ ]]; then
            echo "TF_VAR_oic_appid ends with _APPID"
        else
            error_exit "TF_VAR_oic_appid does not end with _APPID"
        fi    
        store_terraform_tfvars oic_appid $TF_VAR_oic_appid
    fi  

    # API_KEY
    if config_ask api_key "Enter the API key" \
        '{"sensitive":true}'; then
        title "Config - API Key"     
        read -r -p "$config_prompt: " TF_VAR_api_key || return 1
        store_terraform_tfvars api_key $TF_VAR_api_key
    fi  

    # COMPARTMENT_ID
    if config_ask compartment_ocid "Create a new compartment?" \
        '{"choices":["create","reuse"],"format":"ocid1.compartment..."}'; then
        title "Config - Compartment"       
        if accept_request; then
            echo "Check if 'oci-starter' compartment exists"
            STARTER_OCID=`oci iam compartment list --name oci-starter | jq .data[0].id -r`
            if [ -z "$STARTER_OCID" ]; then
                echo "Creating a new 'oci-starter' compartment"
                oci iam compartment create --compartment-id $TF_VAR_tenancy_ocid --description oci-starter --name oci-starter --wait-for-state ACTIVE > $TARGET_DIR/compartment.log 2>&1
                STARTER_OCID=`cat $TARGET_DIR/compartment.log | grep \"id\" | sed 's/"//g' | sed "s/.*id: //g" | sed "s/,//g"`
                while [ "$NAME" != "oci-starter" ]
                do
                    oci iam compartment get --compartment-id=$STARTER_OCID > $TARGET_DIR/waiting.log 2>&1
                    if grep -q "NotAuthorizedOrNotFound" $TARGET_DIR/waiting.log; then
                    echo "Waiting"
                    sleep 2
                    else
                    NAME=`cat $TARGET_DIR/waiting.log | jq -r .data.name`
                    fi
                done
                echo "Compartment created"
            else
                echo "Using the existing 'oci-starter' Compartment"
            fi 
            export TF_VAR_compartment_ocid=$STARTER_OCID
            store_terraform_tfvars compartment_ocid $TF_VAR_compartment_ocid
            echo            
        else
            read_ocid TF_VAR_compartment_ocid "Compartment" ocid1.compartment || return 1
        fi     
        # echo "        The components will be created in the root compartment."
        # export TF_VAR_compartment_ocid=$TF_VAR_tenancy_ocid
    fi
  
    # Vault
    if config_ask vault_ocid "Create a new vault?" \
        '{"choices":["create","reuse"],"format":"ocid1.vault..."}'; then
        title "Config - Vault"       
        if accept_request; then  
            # Comment the 2 lines. The vault will be created.
            sed -i "s/^[ ]*vault_ocid/# vault_ocid/" $PROJECT_DIR/terraform.tfvars     
            sed -i "s/^[ ]*vault_key_ocid/# vault_key_ocid/" $PROJECT_DIR/terraform.tfvars        
            unset TF_VAR_vault_ocid
            unset TF_VAR_vault_key_ocid
        else
            read_ocid TF_VAR_vault_ocid "Vault" ocid1.vault || return 1
            read_ocid TF_VAR_vault_key_ocid "Vault Key" ocid1.key || return 1
        fi     
    fi    

    # OCIDs
    read_ocid TF_VAR_vcn_ocid "Virtual Cloud Network (VCN)" ocid1.vcn 
    read_ocid TF_VAR_web_subnet_ocid "Web Subnet" ocid1.subnet
    read_ocid TF_VAR_app_subnet_ocid "App Private Subnet" ocid1.subnet
    read_ocid TF_VAR_db_subnet_ocid "Database Private Subnet" ocid1.subnet
    # XXXXX
    read_ocid TF_VAR_oke_ocid "Kubernetes Cluster (OKE)" ocid1.cluster
    read_ocid TF_VAR_atp_ocid "Autonomous Datababase" ocid1.autonomousdatabase
    read_ocid TF_VAR_db_ocid "Base Database" ocid1.dbsystem
    read_ocid TF_VAR_mysql_ocid "MySQL" ocid1.mysqldbsystem
    read_ocid TF_VAR_psql_ocid "PostgreSQL" ocid1.postgresqldbsystem
    read_ocid TF_VAR_opensearch_ocid "OpenSearch" ocid1.opensearchcluster
    read_ocid TF_VAR_nosql_ocid "NoSQL Table" ocid1.nosqltable
    read_ocid TF_VAR_oic_ocid "Integration" ocid1.integrationinstance
    read_ocid TF_VAR_apigw_ocid "API Gateway" ocid1.apigateway
    read_ocid TF_VAR_fnapp_ocid "Function Application" ocid1.fnapp
    read_ocid TF_VAR_log_group_ocid "Log Group" ocid1.loggroup
    read_ocid TF_VAR_bastion_ocid "Bastion Instance" ocid1.instance
    read_ocid TF_VAR_project_ocid "Generative AI Project" ocid1.generativeaiproject
    # ? # read_ocid TF_VAR_vault_secret_authtoken_ocid "Enter your Private Subnet OCID" ocid1.subnet

fi

# Include template-specific inputs that have no dedicated question.
config_missing=false
while IFS= read -r variable; do
    key="${variable#TF_VAR_}"
    if [[ "$config_mode" != terminal && -n "${config_seen[$key]:-}" ]]; then
        continue
    fi
    if config_ask "$key" "Set the value for $key in terraform.tfvars or the local profile."; then
        printf '%s\n' "$config_prompt"
        config_missing=true
    fi
done < <(compgen -A variable TF_VAR_)

if [ "$config_mode" != terminal ]; then
    # Each question supplies its key, prompt, and optional JSON details.
    jq -cn '
          $ARGS.positional as $fields |
          [range(0; $fields | length; 3) as $i |
            {id: $fields[$i], variable: ("TF_VAR_" + $fields[$i]), prompt: $fields[$i + 1]} +
            ($fields[$i + 2] | if . == "" then {} else fromjson end)] |
          sort_by(.id) |
          {questions: ., ready: (length == 0)}
        ' --args "${config_questions[@]}"
elif [ "$config_missing" = true ]; then
    return 1
fi
