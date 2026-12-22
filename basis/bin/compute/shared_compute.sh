export OCI_STARTER_COMPUTE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if [ "${OCI_STARTER_SKIP_COMPUTE_ENV:-false}" != true ] && { [[ "${PROJECT_DIR:-}" == "" ]] || { [ "${TF_VAR_developer_bastion:-false}" = true ] && [ "${OCI_STARTER_LOCAL_DEVELOPER:-false}" != true ]; }; } && [[ "${BIN_DIR:-}" != /u01/apps/terraform_common/bin ]] && [ -f "$HOME/compute/tf_env.sh" ]; then
    . $HOME/compute/tf_env.sh
    export TF_VAR_namespace=$OBJECT_STORAGE_NAMESPACE
    export IS_BASTION="true"
    export TARGET_DIR="$HOME/target"
    mkdir -p $TARGET_DIR
    if [ "$0" != "-bash" ]; then
        export APP_DIR="${SCRIPT_DIR#*/app/}"
        export APP_NAME="${APP_DIR//\//-}"
    fi
fi

# -- Shared Compute Functions -----------------------------------------------

# -- is_local_bastion -------------------------------------------------------
# Compare the current OCI instance OCID with the configured bastion OCID.
is_local_bastion() {
    [[ "${TF_VAR_bastion_ocid:-}" != "" ]] || return 1
    local instance_id
    instance_id=$(curl --noproxy '*' --connect-timeout 1 --max-time 3 -fsS \
        -H 'Authorization: Bearer Oracle' \
        http://169.254.169.254/opc/v2/instance/id 2>/dev/null) || return 1
    [ "$instance_id" = "$TF_VAR_bastion_ocid" ]
}

# -- title ------------------------------------------------------------------
title() {
    line='-------------------------------------------------------------------------'
    NAME=$1
    echo
    echo "-- $NAME ${line:${#NAME}}"
    echo  
}
export -f title

# -- auto_echo --------------------------------------------------------------
auto_echo() {
    if [[ "$SILENT_MODE" == "" ]]; then
        echo "$1"
    fi  
}
export -f auto_echo

# -- debug ------------------------------------------------------------------
debug() {
    if [ "$DEBUG_MODE" == "true" ]; then
        echo "$1"
    fi  
}
export -f debug

# -- error_exit -------------------------------------------------------------
error_exit() {
    echo
    LEN=${#BASH_LINENO[@]}
    printf "%-40s %-10s %-20s\n" "STACK TRACE"  "LINE" "FUNCTION"
    for (( INDEX=${LEN}-1; INDEX>=1; INDEX--))
    do
        printf "   %-37s %-10s %-20s\n" ${BASH_SOURCE[${INDEX}]#$PROJECT_DIR/}  ${BASH_LINENO[$(($INDEX-1))]} ${FUNCNAME[${INDEX}]}
    done

    if [ "$1" != "" ]; then
        echo
        echo "ERROR: $1"
    fi
    exit 1
}
export -f error_exit

# -- exit_on_error ----------------------------------------------------------
exit_on_error() {
    RESULT=$?
    if [ $RESULT -eq 0 ]; then
        echo "Success - $1"
    else
        title "EXIT ON ERROR - HISTORY - $1 "
        history 2 | cut -c1-256
        error_exit "Command Failed (RESULT=$RESULT)"
    fi  
}
export -f exit_on_error

# -- dnf_makecache ----------------------------------------------------------
dnf_makecache() {
    # Wait that the machine is ready
    title "dnf makecache"
    success=0
    for i in {1..10}; do
        if sudo dnf makecache; then
            success=1
            echo "DNF MakeCache: Success"
            break
        fi
        echo "Waiting 10 secs for yum repositories... ($i/10)"
        sleep 10
    done

    if [ "$success" -eq 0 ]; then
        echo "ERROR: Yum repositories are still not reachable after 100 seconds."
        exit 1
    fi
}
export -f dnf_makecache

# -- replace_db_user_password_in_file ----------------------------------------
replace_db_user_password_in_file() {
    # Replace DB_USER DB_PASSWORD
    CONFIG_FILE=$1
    if [ -f $CONFIG_FILE ]; then 
        sed -i "s/##DB_USER##/$TF_VAR_db_user/" $CONFIG_FILE
        sed -i "s/##DB_PASSWORD##/$TF_VAR_db_password/" $CONFIG_FILE
        sed -i "s%##JDBC_URL##%$JDBC_URL%" $CONFIG_FILE
    fi
}  
export -f replace_db_user_password_in_file

# -- app_dir_list -----------------------------------------------------------
app_dir_list() {
    # Dir with start.sh or install.sh or build.sh or Dockerfile or k8s.yaml
    # ex: db rest ui
    find . -maxdepth 3 -type f \( -name "start.sh" -o -name "install.sh" -o -name "build.sh" -o -name "Dockerfile" -o -name "k8s.yaml" \) | xargs -n1 dirname | sed "s#^./##" | sort -u
}
export -f app_dir_list

# -- install_java -----------------------------------------------------------
install_java() {
  # Install the JVM (jdk or graalvm)
    if [ "$TF_VAR_java_vm" != "jdk" ]; then
        if grep -q 'export JAVA_HOME' $HOME/.bashrc; then
            echo "Java already installed " 
            return
        fi
        # GraalVM
        if [ "$TF_VAR_java_version" == 8 ]; then
            sudo dnf install -y graalvm21-ee-8-jdk 
            export JAVA_HOME=/usr/lib64/graalvm/graalvm22-ee-java8
        elif [ "$TF_VAR_java_version" == 11 ]; then
            sudo dnf install -y graalvm22-ee-11-jdk
            export JAVA_HOME=/usr/lib64/graalvm/graalvm22-ee-java11
        elif [ "$TF_VAR_java_version" == 17 ]; then
            sudo dnf install -y graalvm22-ee-17-jdk 
            export JAVA_HOME=/usr/lib64/graalvm/graalvm22-ee-java17
        elif [ "$TF_VAR_java_version" == 21 ]; then
            sudo dnf install -y graalvm-21-jdk
            export JAVA_HOME=/usr/lib64/graalvm/graalvm-java21
        else
            sudo dnf install -y graalvm-25-jdk
            export JAVA_HOME=/usr/lib64/graalvm/graalvm-java25    
            # sudo update-alternatives --set native-image $JAVA_HOME/lib/svm/bin/native-image
        fi   
        sudo update-alternatives --set java $JAVA_HOME/bin/java
    else
        # JDK 
        # Needed due to concurrency
        sudo dnf install -y alsa-lib 
        if [ "$TF_VAR_java_version" == 8 ]; then
            sudo dnf install -y java-1.8.0-openjdk
        elif [ "$TF_VAR_java_version" == 11 ]; then
            sudo dnf install -y java-11  
        elif [ "$TF_VAR_java_version" == 17 ]; then
            sudo dnf install -y java-17        
        elif [ "$TF_VAR_java_version" == 21 ]; then
            sudo dnf install -y java-21         
        else
            sudo dnf install -y java-25  
            # Trick to find the path
            # cd -P "/usr/java/latest"
            # export JAVA_LATEST_PATH=`pwd`
            # cd -
            # sudo update-alternatives --set java $JAVA_LATEST_PATH/bin/java
        fi
        export JAVA_HOME=$(dirname $(dirname $(readlink -f $(which java))))
    fi
    echo "export JAVA_HOME=${JAVA_HOME}" >> $HOME/.bashrc    

    # JMS agent deploy (to fleet_ocid )
    if [ -f jms_agent_deploy.sh ]; then
        chmod +x jms_agent_deploy.sh
        sudo ./jms_agent_deploy.sh
    fi

  # Build on Bastion
    if [ "$TF_VAR_build_host" == "bastion" ]; then 
        # sudo dnf install -y maven
        if [ ! -d $HOME/maven ]; then
            BASE_URL="https://dlcdn.apache.org/maven/maven-3"
            LATEST_VERSION=$(
                wget -qO- "$BASE_URL/" |
                grep -oE 'href="[0-9]+\.[0-9]+\.[0-9]+/' |
                sed 's|href="||;s|/||' |
                sort -V |
                tail -1
            )
            FILE="apache-maven-${LATEST_VERSION}-bin.tar.gz"
            URL="${BASE_URL}/${LATEST_VERSION}/binaries/${FILE}"
            echo "Downloading Maven ${LATEST_VERSION}..."
            wget -nv "$URL"
            tar xfz $FILE
            mv apache-maven-${LATEST_VERSION} $HOME/maven
            rm $FILE
            export PATH=$HOME/maven/bin:$PATH
            echo "export PATH=$HOME/maven/bin:$PATH" >> $HOME/.bashrc 
        fi
    fi
}
export -f install_java

# -- install_tnsname  -------------------------------------------------------
install_tnsname() {
    # Run SQLCl
    # Install the tables
    if [[ "${PROJECT_DIR:-}" != "" ]] && [ -d "$PROJECT_DIR/src/app/db" ] && { [ "${TF_VAR_developer_bastion:-false}" != true ] || [ "${OCI_STARTER_LOCAL_DEVELOPER:-false}" = true ]; }; then
        export TNS_ADMIN="$PROJECT_DIR/src/app/db"
    else
        export TNS_ADMIN="$HOME/app/db"
    fi
    mkdir -p "$TNS_ADMIN"
    cat > "$TNS_ADMIN/tnsnames.ora" <<EOT
DB = $DB_URL
EOT
}
export -f install_tnsname

# -- download  --------------------------------------------------------------
function download()
{
   echo "Downloading - $1"
   wget -nv $1
}
export -f download

# -- file_replace_variables -------------------------------------------------
# Function to replace ##VARIABLE_NAME## in a file
# Replace ##OPTIONAL/VARIABLE_NAME## by variables if it exists or __NOT_USED__

file_replace_variables() {
  local file="$1"
  local temp_file=$(mktemp)

  echo "Replace variables in file: $1"
  while IFS= read -r line || [[ "$line" != "" ]]; do
    while [[ $line =~ (.*)##(.*)##(.*) ]]; do
      local var_name="${BASH_REMATCH[2]}"
      debug "- variable: ${var_name}"

      if [[ ${var_name} =~ OPTIONAL/(.*) ]]; then
         var_name2="${BASH_REMATCH[1]}"
         var_value="${!var_name2}"
         if [ "$var_value" == "" ]; then
            var_value="__NOT_USED__"
         fi
      else
        var_value="${!var_name}"       
        if [ "$var_value" == "" ]; then
            echo "ERROR: Environment variable '${var_name}' is not defined."
            error_exit
        fi
      fi
      line=${line/"##${var_name}##"/${var_value}}
    done

    echo "$line" >> "$temp_file"
  done < "$file"

  mv "$temp_file" "$file"
}
export -f file_replace_variables 

# -- install_sqlcl  ---------------------------------------------------------
install_sqlcl() {
    install_java
    install_tnsname
    cd $HOME/app/db
    if [ ! -f sqlcl-latest.zip ]; then
        download https://download.oracle.com/otn_software/java/sqldeveloper/sqlcl-latest.zip
        rm -Rf sqlcl
        unzip sqlcl-latest.zip
    fi 
    cd -
}  
export -f install_sqlcl

# -- install_python  --------------------------------------------------------
install_python() {
    sudo dnf install -y python3.12 python3.12-pip python3-devel wget
    if sudo update-alternatives --query python >/dev/null 2>&1; then
        sudo update-alternatives --set python /usr/bin/python3.12
    fi
    curl -LsSf https://astral.sh/uv/install.sh | sh
    if [ ! -d myenv ]; then
        uv venv myenv
    fi
    source myenv/bin/activate
    if [ -f requirements.txt ]; then 
      uv pip install -r requirements.txt
    fi 
    if [ -f src/requirements.txt ]; then 
      uv pip install -r src/requirements.txt
    fi 
}
export -f install_python

# -- install_libreoffice  ---------------------------------------------------
install_libreoffice() {
    export STABLE_VERSIONS=`curl -s https://download.documentfoundation.org/libreoffice/stable/`
    # export LIBREOFFICE_VERSION=`echo $STABLE_VERSIONS | sed 's/.*<td valign="top">//' | sed 's/\/<\/a>.*//' | sed 's/.*\/">//'`
    # Version 26.2 is incompatible with RHEL8...
    export LIBREOFFICE_VERSION=`echo $STABLE_VERSIONS | sed 's/.*>25.8/25.8/' | sed 's/\/<\/a>.*//' | sed 's/.*\/">//'`
    echo LIBREOFFICE_VERSION=$LIBREOFFICE_VERSION
    cd /tmp
    export LIBREOFFICE_TGZ="LibreOffice_${LIBREOFFICE_VERSION}_Linux_x86-64_rpm.tar.gz"
    if [ ! -f $LIBREOFFICE_TGZ ]; then
        sudo dnf group install -y "Server with GUI"

        download https://download.documentfoundation.org/libreoffice/stable/${LIBREOFFICE_VERSION}/rpm/x86_64/$LIBREOFFICE_TGZ
        tar -xzvf $LIBREOFFICE_TGZ
        cd LibreOffice*/RPMS
        sudo dnf install *.rpm -y
    fi 
    export LIBRE_OFFICE_EXE=`find ${PATH//:/ } -maxdepth 1 -executable -name 'libreoffice*' | grep "libreoffice"`
    echo LIBRE_OFFICE_EXE=$LIBRE_OFFICE_EXE
    cd -
} 
export -f install_libreoffice   

# -- install_chrome  --------------------------------------------------------
install_chrome() {
    cd /tmp
    export CHROME_RPM="google-chrome-stable_current_x86_64.rpm"
    if [ ! -f $CHROME_RPM ]; then
      cd /tmp
      download https://dl.google.com/linux/direct/$CHROME_RPM
      sudo dnf localinstall -y $CHROME_RPM
    fi
    cd -
} 
export -f install_chrome   

# -- install_instant_client  ------------------------------------------------

# Install InstantClient (including SqlPlus)
install_instant_client() {
    install_tnsname
    if command -v sqlplus >/dev/null 2>&1; then return 0; fi
    if [ "${TF_VAR_developer_bastion:-false}" = true ]; then
        echo 'SQL*Plus is missing; ask the administrator to install it on the bastion.' >&2
        return 1
    fi

    # Install SQL*InstantClient
    if [[ `arch` == "aarch64" ]]; then
        sudo dnf install -y oracle-release-el8 
        sudo dnf install -y oracle-instantclient19.19-basic oracle-instantclient19.19-sqlplus oracle-instantclient19.19-tools
    else
        export INSTANT_VERSION=23.26.2.0.0-2.el10.x86_64
        cd /tmp
        if [ ! -f /tmp/oracle-instantclient-basic-${INSTANT_VERSION}.rpm ]; then
            wget -nv https://download.oracle.com/otn_software/linux/instantclient/2326200v2/oracle-instantclient-basic-${INSTANT_VERSION}.rpm
            wget -nv https://download.oracle.com/otn_software/linux/instantclient/2326200v2/oracle-instantclient-sqlplus-${INSTANT_VERSION}.rpm
            wget -nv https://download.oracle.com/otn_software/linux/instantclient/2326200v2/oracle-instantclient-tools-${INSTANT_VERSION}.rpm
            wget -nv https://download.oracle.com/otn_software/linux/instantclient/2326200v2/oracle-instantclient-devel-${INSTANT_VERSION}.rpm
            sudo dnf install -y oracle-instantclient-basic-${INSTANT_VERSION}.rpm oracle-instantclient-sqlplus-${INSTANT_VERSION}.rpm oracle-instantclient-tools-${INSTANT_VERSION}.rpm oracle-instantclient-devel-${INSTANT_VERSION}.rpm
        fi 
        cd -
    fi
}
export -f install_instant_client   

# -- install_mysql_yum_repo  ------------------------------------------------

install_mysql_yum_repo() {
    sudo tee /etc/yum.repos.d/mysql97-community.repo > /dev/null <<'EOF'
[ol10_mysql97_community]
name=Oracle Linux 10 MySQL 9.7 Community
baseurl=https://yum.oracle.com/repo/OracleLinux/OL10/MySQL97/community/x86_64/
enabled=1
gpgcheck=1
gpgkey=https://yum.oracle.com/RPM-GPG-KEY-oracle-ol10
EOF

    sudo tee /etc/yum.repos.d/mysql97-tools-community.repo > /dev/null <<'EOF'
[ol10_mysql97_tools_community]
name=Oracle Linux 10 MySQL 9.7 Tools Community
baseurl=https://yum.oracle.com/repo/OracleLinux/OL10/MySQL97/tools/community/x86_64/
enabled=1
gpgcheck=1
gpgkey=https://yum.oracle.com/RPM-GPG-KEY-oracle-ol10
EOF
    sudo dnf makecache
}
export -f install_mysql_yum_repo  

# -- create_self_signed_ip_certificate --------------------------------------

create_self_signed_ip_certificate()
{
    mkdir -p certificate
    cd certificate
    # IP Certificate Request      
    cat > san.cnf << EOF     
[req]
default_bits = 2048
prompt = no
default_md = sha256
req_extensions = req_ext
distinguished_name = dn

[dn]
C = US
ST = State
L = City
O = Organization
CN = $BASTION_IP

[req_ext]
subjectAltName = @alt_names

[alt_names]
IP.1 = $BASTION_IP
EOF

    # Generate the key and the chain      
    openssl genrsa -out server.key 2048
    openssl req -new -key server.key -out server.csr -config san.cnf
    openssl x509 -req -in server.csr -signkey server.key -out server.crt -days 365 -extensions req_ext -extfile san.cnf
    cd -

    cat > nginx_tls.conf << EOF     
# Self Signed IP Certificate     
server {
    server_name  $BASTION_IP; 
    root         /usr/share/nginx/html;

    # Load configuration files for the default server block.
    include /etc/nginx/default.d/*.conf;

    error_page 404 /404.html;
        location = /40x.html {
    }

    error_page 500 502 503 504 /50x.html;
        location = /50x.html {
    }
    listen [::]:443 ssl ipv6only=on; 
    listen 443 ssl; 
    ssl_certificate /home/opc/app/ui/certificate/server.crt; 
    ssl_certificate_key /home/opc/app/ui/certificate/server.key; 

    ssl_session_cache shared:le_nginx_SSL:10m;
    ssl_session_timeout 1440m;
    ssl_session_tickets off;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;

    ssl_ciphers "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:DHE-RSA-AES128-GCM-SHA256:DHE-RSA-AES256-GCM-SHA384";
}
EOF
}
export -f create_self_signed_ip_certificate 

# -- install_ngnix ----------------------------------------------------------

install_ngnix() {
    title "NGINX"
    sudo dnf install nginx -y > /tmp/dnf_nginx.log

    # Default: location /app/ { proxy_pass http://localhost:8080 }
    if [ -f nginx_app.conf ]; then
        cp nginx_app.conf /tmp/nginx_app.conf
        file_replace_variables /tmp/nginx_app.conf
        sudo cp /tmp/nginx_app.conf /etc/nginx/default.d/.
    fi

    # TLS
    if [ ! -f nginx_tls.conf ]; then
        create_self_signed_ip_certificate  
    fi

    echo "Adding nginx_tls.conf"
    sudo cp nginx_tls.conf /etc/nginx/conf.d/.
    sudo awk -i inplace '/# HTTPS server/ && !x {print "        include conf.d/nginx_tls.conf;"; x=1} 1' /etc/nginx/nginx.conf

    # SE Linux (for proxy_pass)
    sudo setsebool -P httpd_can_network_connect 1

    # Start it
    sudo systemctl enable nginx
    sudo systemctl restart nginx

    if [ -d html ]; then
        # Copy the index file after the installation of nginx
        sudo cp -r html/* /usr/share/nginx/html/
    fi

    # Firewalld
    sudo firewall-cmd --zone=public --add-port=80/tcp --permanent
    sudo firewall-cmd --zone=public --add-port=443/tcp --permanent
    sudo firewall-cmd --zone=public --add-port=8080/tcp --permanent
    sudo firewall-cmd --reload

    # -- Util -------------------------------------------------------------------
    sudo dnf install -y psmisc
}
export -f install_ngnix 

# -- install_nodejs -----------------------------------------------------

install_nodejs() {
    # sudo dnf module enable -y nodejs:20
    # sudo dnf module install -y nodejs
    sudo dnf install -y nodejs 
}
export -f install_nodejs     

# -- install_cline_cli -----------------------------------------------------
# https://docs.cline.bot/cline-cli/installation

install_cline_cli() {
    install_nodejs
    sudo npm install -g cline
    cline version
    if [ "$TF_VAR_genai_api_key" == "" ]; then
        echo "<install_cline_cli> SKIP: Missing variables TF_VAR_genai_api_key=$TF_VAR_genai_api_key"
    else 
        # cline auth -p openai -k $TF_VAR_genai_api_key -b https://inference.generativeai.${TF_VAR_region}.oci.oraclecloud.com -m $TF_VAR_genai_model
        cline auth -p openai -k $TF_VAR_genai_api_key -b https://inference.generativeai.us-chicago-1.oci.oraclecloud.com -m xai.grok-4.3
    fi 
}
export -f install_cline_cli 

# -- install_opencode -----------------------------------------------------
# https://opencode.ai/docs/

install_opencode() {
    echo "<install_opencode>"
    curl -fsSL https://opencode.ai/install | bash

    mkdir -p ~/.local/share/opencode

    local base_url="https://inference.generativeai.us-chicago-1.oci.oraclecloud.com/20231130/actions/v1"
    local model_id="xai.grok-4.3"
    local model_name="Grok 4.3"


    if [[ "${TF_VAR_genai_endpoint_ocid:-}" != "" ]]; then
        local oci_region
        oci_region="$(printf '%s' "$TF_VAR_genai_endpoint_ocid" | cut -d. -f4)"
        base_url="https://inference.generativeai.${oci_region}.oci.oraclecloud.com/20231130/actions/v1"
        model_id="$TF_VAR_genai_endpoint_ocid"
        model_name="DAC"
    fi

    mkdir -p $HOME/.config/opencode
    cat > $HOME/.config/opencode/opencode.json <<EOF
{
  "\$schema": "https://opencode.ai/config.json",
  "provider": {
    "oci-genai": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "OCI Generative AI",
      "options": {
        "baseURL": "${base_url}",
        "apiKey": "{file:~/.config/opencode/oci-genai-api-key}"
      },
      "models": {
        "${model_id}": {
          "name": "${model_name}"
        }
      }
    }
  },
  "model": "oci-genai/${model_id}"
}
EOF
    echo "<install_opencode> ~/.config/opencode/opencode.json created" 
    echo "$TF_VAR_genai_api_key" > ~/.config/opencode/oci-genai-api-key
    chmod 600 ~/.config/opencode/oci-genai-api-key
    echo "<install_opencode> ~/.config/opencode/oci-genai-api-key created" 

    export PATH=$HOME/.opencode/bin:$PATH    
}
export -f install_opencode 

# -- Install Docker-CE ------------------------------------------------------

install_docker_ce() {
    # Docker-CE
    sudo dnf config-manager --add-repo=https://download.docker.com/linux/centos/docker-ce.repo
    sudo dnf install -y docker-ce
    sudo usermod -aG docker opc
    sudo systemctl enable docker
    sudo systemctl start docker
}
export -f install_docker_ce

# -- Install Docker tools ---------------------------------------------------

install_docker_tools() {
    # Docker 
    # sudo dnf install -y docker
    # sudo touch /etc/containers/nodocker
    
    # Kubectl is the last installed tool. If it is already installed. This means the rest is installed too.
    if [ ! -f $HOME/bin/kubectl ]; then
        # Install Docker CE and not podman since podman compose is very unstable
        install_docker_ce
        
        # oci cli
        sudo dnf install -y git python-oci-cli
        if [ -f $HOME/.oci/config ]; then
            oci setup repair-file-permissions --file $HOME/.oci/config
        fi 
        if [ -f $HOME/.oci/oci_api_key.pem ]; then
            oci setup repair-file-permissions --file $HOME/.oci/oci_api_key.pem    
        fi 
        echo "export OCI_CLI_AUTH=instance_principal" >> ~/.bashrc  

        # kubectl
        mkdir -p $HOME/bin
        cd $HOME/bin
        if [ `arch` == "x86_64" ]; then
            ARCH_PREFIX=amd64
        else
            ARCH_PREFIX=arm64
        fi
        curl -LO https://dl.k8s.io/release/$(curl -L -s https://dl.k8s.io/release/stable.txt)/bin/linux/${ARCH_PREFIX}/kubectl
        chmod +x kubectl
        echo "source <(kubectl completion bash)" >> ~/.bashrc
        cd -
    fi
}
export -f install_docker_tools

# -- get_docker_prefix ------------------------------------------------------
get_docker_prefix() {
    export DOCKER_PREFIX_NO_OCIR=${CONTAINER_PREFIX:-${TF_VAR_prefix}}
    export DOCKER_PREFIX=${OCIR_HOST}/${OBJECT_STORAGE_NAMESPACE}/${DOCKER_PREFIX_NO_OCIR}
    auto_echo DOCKER_PREFIX=$DOCKER_PREFIX
}
export -f get_docker_prefix 

# -- docker_build ------------------------------------------------------------
docker_build() {
    local APP=$1
    if [ "$IS_BASTION" == "true" ] && [[ "${DOCKER_DEFAULT_PLATFORM:-}" == "" ]]; then
        # The bastion does not source auto_env.sh; build for its local CPU.
        export DOCKER_DEFAULT_PLATFORM="linux/$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')"
    fi
    case "${DOCKER_DEFAULT_PLATFORM:-}" in
        linux/amd64|linux/arm64) ;;
        *)
            echo "ERROR: Docker platform is missing or invalid. Set linux/amd64 or linux/arm64 in auto_env.sh before docker_build." >&2
            return 1
            ;;
    esac
    if [ "$IS_BASTION" != "true" ] && [ "${DOCKER_TARGET_PLATFORM:-}" != "$DOCKER_DEFAULT_PLATFORM" ]; then
        echo "ERROR: Docker platform $DOCKER_DEFAULT_PLATFORM does not match auto_env.sh target ${DOCKER_TARGET_PLATFORM:-<unset>}." >&2
        return 1
    fi
    echo "DOCKER_DEFAULT_PLATFORM=$DOCKER_DEFAULT_PLATFORM"
    if [ "$TF_VAR_java_vm" == "graalvm-native" ]; then
        docker build --platform $DOCKER_DEFAULT_PLATFORM -f Dockerfile.native -t ${TF_VAR_prefix}-${APP}:latest . 
    else
        docker build --platform $DOCKER_DEFAULT_PLATFORM -t ${TF_VAR_prefix}-${APP}:latest . 
    fi    
    exit_on_error "Docker Build $APP"
    ocir_docker_push_app ${APP}
}
export -f docker_build

# -- copy_replace_apply_target_oke ------------------------------------------

# Apply k8s file after replacing the variables 
copy_replace_apply_target_oke() {
  FILEPATH="$1"  
  APP="$2"
  FILENAME="${FILEPATH##*/}"
  echo "-- kubectl apply -- $FILENAME --"
  mkdir -p $TARGET_DIR/oke
  cp $FILEPATH $TARGET_DIR/oke/${APP}-${FILENAME}
  file_replace_variables $TARGET_DIR/oke/${APP}-${FILENAME}
  kubectl apply -f $TARGET_DIR/oke/${APP}-${FILENAME}
}
export -f copy_replace_apply_target_oke 

# -- ocir_acquire_token -----------------------------------------------------

ocir_acquire_token() (
    set +x
    python3 - "${1:-${OCIR_HOST:-}}" "${2:-${TF_VAR_region:-}}" <<'PY'
import base64
import json
import subprocess
import sys
import time

host, region = sys.argv[1:]
if not host or not region:
    sys.exit('Registry host and region are required')

command = [
    'oci', 'raw-request', '--region', region, '--http-method', 'GET',
    '--target-uri', f'https://{host}/20180419/docker/token',
    '--connection-timeout', '5', '--read-timeout', '15', '--max-retries', '0',
]
for attempt in range(3):
    try:
        result = subprocess.run(command, check=True, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, universal_newlines=True, timeout=25)
        token = json.loads(result.stdout)['data']['token']
        part = token.split('.')[1]
        expiry = json.loads(base64.urlsafe_b64decode(part + '=' * (-len(part) % 4)))['exp']
        if type(expiry) in (int, float) and int(expiry) >= int(time.time()) + 3000:
            print(token)
            sys.exit(0)
    except (OSError, subprocess.SubprocessError, ValueError, OverflowError,
            KeyError, IndexError, TypeError, AttributeError):
        pass
    if attempt < 2:
        time.sleep(2)

sys.exit('Fresh registry token acquisition or lifetime validation failed')
PY
)
export -f ocir_acquire_token

# -- docker_token -----------------------------------------------------------

docker_token() {
    set +x
    if [[ "${DOCKER_TOKEN:-}" == "" ]] || ! printf '%s' "$DOCKER_TOKEN" | python3 -c 'import base64,json,sys,time; p=sys.stdin.read().split("."); s=p[1] if len(p)>1 else ""; sys.exit(0 if s and json.loads(base64.urlsafe_b64decode(s+"="*(-len(s)%4))).get("exp",0)>time.time()+300 else 1)' 2>/dev/null; then
        DOCKER_TOKEN=$(ocir_acquire_token) || return $?
        export DOCKER_TOKEN
        echo "Registry token acquired."
    else
        echo "Using unexpired registry build token."
    fi
}
export -f docker_token

# -- docker_login -----------------------------------------------------------

docker_login() {
    echo "<docker_login>"
    get_docker_prefix
    # Login only if needed
    if ! docker system info 2>/dev/null | grep -q "Username"; then
        docker_token || return $?
        printf '%s\n' "$DOCKER_TOKEN" | docker login -u BEARER_TOKEN --password-stdin "${OCIR_HOST}"
    fi
    exit_on_error "Docker Login"
}
export -f docker_login

# -- k8s_create_ocirsecret --------------------------------------------------

k8s_create_ocirsecret() {
    # Always inspect centrally managed credentials, including repeated builds.
    ocir_secret_manage ensure || return $?
    export K8S_OCIRSECRET_CREATED=true
}
export -f k8s_create_ocirsecret

# -- k8s_create_db_secret --------------------------------------------------

k8s_create_db_secret() {
    # Create secrets
    kubectl delete secret ${TF_VAR_prefix}-db-secret --ignore-not-found=true
    db_schema_get
    kubectl create secret generic ${TF_VAR_prefix}-db-secret --from-literal=db_user=$DB_SCHEMA --from-literal=db_password=$TF_VAR_db_password --from-literal=db_url=$DB_URL --from-literal=jdbc_url=$JDBC_URL --from-literal=TF_VAR_compartment_ocid=$TF_VAR_compartment_ocid --from-literal=TF_VAR_nosql_endpoint=$TF_VAR_nosql_endpoint
    exit_on_error "k8s_create_db_secret"
}
export -f k8s_create_db_secret


# -- ocir_docker_push_app -------------------------------------------------------
ocir_docker_push_app() {
    # Docker Login
    APP=$1
    title "OCIR Docker Push - $APP" 
    docker_login
    export DOCKER_IMG_VERSION=$(date +%Y-%m-%d-%H-%M-%S)
    docker tag ${TF_VAR_prefix}-${APP} ${DOCKER_PREFIX}/${TF_VAR_prefix}-${APP}:${DOCKER_IMG_VERSION}
    oci artifacts container repository create --compartment-id $TF_VAR_compartment_ocid --display-name ${DOCKER_PREFIX_NO_OCIR}/${TF_VAR_prefix}-${APP} 2>/dev/null
    docker push ${DOCKER_PREFIX}/${TF_VAR_prefix}-${APP}:${DOCKER_IMG_VERSION}
    exit_on_error "docker push ${APP}"
    echo "${DOCKER_PREFIX}/${TF_VAR_prefix}-${APP}:${DOCKER_IMG_VERSION}" > $TARGET_DIR/docker_image_${APP}.txt

    if [ "$TF_VAR_deploy_type" == "hosted_app" ]; then
        "$BIN_DIR/hosted_app_cli.sh" \
            --app "$APP" \
            --image "$(cat "$TARGET_DIR/docker_image_${APP}.txt")" \
            --environment-file "$PROJECT_DIR/src/app/$APP/app.env"
        exit_on_error "Hosted App CLI deployment $APP"
    elif [ "$TF_VAR_deploy_type" == "kubernetes" ]; then
        oke_deploy_app ${APP}
    fi
}
export -f ocir_docker_push_app

# -- ocir_docker_push -------------------------------------------------------
ocir_docker_push () {
    # Docker Login
    echo DOCKER_PREFIX=$DOCKER_PREFIX

    # Push image in registry
    for APP_NAME in `app_name_list_build`; do
        if [[ "$(docker images -q ${TF_VAR_prefix}-${APP_NAME} 2> /dev/null)" != "" ]]; then
            ocir_docker_push_app ${APP_NAME}
        fi
    done
}
export -f ocir_docker_push

# -- oke_deploy_app ------------------------------------------------------------
oke_deploy_app() {
    APP=$1  
    title "Deploy to OKE - $APP"  
    # Refresh on first build
    k8s_create_ocirsecret || return $?
    if [ -f k8s.yaml ]; then
        copy_replace_apply_target_oke k8s.yaml $APP || return $?
    fi
    if [ -f k8s-httproute.yaml ]; then
        copy_replace_apply_target_oke k8s-httproute.yaml $APP || return $?
    fi
}
export -f oke_deploy_app

# -- oke_get_gateway_ip -----------------------------------------------------
oke_get_gateway_ip() {
    if [ "$TF_VAR_gateway_ip" == "" ]; then
        export TF_VAR_gateway_ip=$(kubectl get gateway oke-gateway -n gateway -o json | jq -r '.status.addresses[].value | select(startswith("10.") | not)')
    fi
}
export -f oke_get_gateway_ip

# -- dns_delete_entry --------------------------------------------------------
# Delete a public A record, optionally checking the IP recorded at creation.
# Usage: dns_delete_entry <zone-name-or-id> <hostname> [expected-ip]
dns_delete_entry() {
    local zone="$1" hostname="$2" expected_ip="${3:-}"
    local record zone_response etag attempt delete_error delete_status
    if [[ "$zone" == "" ]] || [[ "$hostname" == "" ]]; then
        echo "ERROR: DNS deletion requires a zone and hostname" >&2
        return 1
    fi
    # DELETE validates the zone ETag. GET RRSet can return the older version
    # when that RRSet last changed, so its ETag must not be used for deletion.
    # Read the zone first: any concurrent change during the subsequent record
    # ownership check invalidates the conditional DELETE and triggers a retry.
    for attempt in 1 2 3; do
        zone_response=$(oci dns zone get --zone-name-or-id "$zone" --scope GLOBAL) || return 1
        etag=$(printf '%s' "$zone_response" | jq -er '.etag | select(type == "string" and length > 0)') || return 1
        record=$(oci dns record rrset get --zone-name-or-id "$zone" \
            --domain "$hostname" --rtype A --scope GLOBAL) || return 1
        if ! printf '%s' "$record" | jq -e '.data.items | type == "array"' >/dev/null; then
            echo "ERROR: Invalid DNS response for $hostname" >&2
            return 1
        fi
        if [ "$(printf '%s' "$record" | jq '.data.items | length')" -eq 0 ]; then
            echo "DNS record already absent: $hostname"
            return 0
        fi
        if [[ "$expected_ip" != "" ]] && ! printf '%s' "$record" | jq -e --arg ip "$expected_ip" \
            '.data.items | length == 1 and .[0].rdata == $ip' >/dev/null; then
            echo "ERROR: DNS record $hostname has changed since creation; keeping its marker" >&2
            return 1
        fi
        if delete_error=$(oci dns record rrset delete --zone-name-or-id "$zone" \
            --domain "$hostname" --rtype A --scope GLOBAL --if-match "$etag" --force 2>&1); then
            return 0
        else
            delete_status=$?
        fi
        if [ "$attempt" -eq 3 ] || ! printf '%s' "$delete_error" | \
            grep -Eq '"code"[[:space:]]*:[[:space:]]*"NoEtagMatch"'; then
            printf '%s\n' "$delete_error" >&2
            return "$delete_status"
        fi
        echo "DNS changed during deletion of $hostname; refreshing before retry ($attempt/3)" >&2
        sleep 1
    done
}
export -f dns_delete_entry

# -- is_deploy_compute ------------------------------------------------------
is_deploy_compute() {
    if [ "$TF_VAR_deploy_type" == "public_compute" ] || [ "$TF_VAR_deploy_type" == "private_compute" ] || [ "$TF_VAR_deploy_type" == "instance_pool" ]; then
        return 0
    else
        return 1
    fi
}
export -f is_deploy_compute

# -- build_ui ---------------------------------------------------------------
build_ui() {
    cd $SCRIPT_DIR
    if is_deploy_compute; then
        if [ "$IS_BASTION" != "" ]; then
            ./install.sh
        else 
            mkdir -p $TARGET_DIR/compute/app/ui/html
            cp -r html/* $TARGET_DIR/compute/app/ui/html/.
            cp nginx* $TARGET_DIR/compute/app/ui/.
            cp install.sh $TARGET_DIR/compute/app/ui/.
        fi
    elif [ "$TF_VAR_deploy_type" == "function" ]; then 
        if [ -d html ]; then 
            oci os object bulk-upload -ns $OBJECT_STORAGE_NAMESPACE -bn ${TF_VAR_prefix}-public-bucket --src-dir html --overwrite --content-type auto
        else 
            echo "<build_ui> No html directory"
        fi
    else
        # Kubernetes and Container Instances
        docker_build ui
    fi 
}
export -f build_ui 

# -- java_build_common ------------------------------------------------------
java_build_common() {
    if [ "${OCI_CLI_CLOUD_SHELL,,}" == "true" ]; then
        # csruntimectl is a function defined in /etc/bashrc.cloudshell
        . /etc/bashrc.cloudshell
        export JAVA_ID=`csruntimectl java list | grep jdk-17 | sed -e 's/^.*\(graal[^ ]*\) .*$/\1/'`
        csruntimectl java set $JAVA_ID
    fi

    if [ -f $TARGET_DIR/jms_agent_deploy.sh ]; then
        cp $TARGET_DIR/jms_agent_deploy.sh $TARGET_DIR/compute/.
    fi

    if [ -f $PROJECT_DIR/../terraform_common/target/jms_agent_deploy.sh ]; then
        cp $PROJECT_DIR/../terraform_common/target/jms_agent_deploy.sh $TARGET_DIR/compute/.
    fi
}
export -f java_build_common 

# -- build_rsync ------------------------------------------------------------
build_rsync() {
    if [ "$IS_BASTION" != "" ]; then
        return
    fi
 
    if [ "$1" == "" ]; then
        error_exit "Missing src parameter"
    fi

    if [ "$1" == "target" ]; then
        # In Java, copy the *.sh and the target 
        mkdir -p $TARGET_DIR/compute/app/$APP_DIR/target
        cp *.sh $TARGET_DIR/compute/app/$APP_DIR/.
        rsync -av --progress $1/ $TARGET_DIR/compute/app/$APP_DIR/target --exclude starter --exclude terraform.tfvars
    else
        mkdir -p $TARGET_DIR/compute/app/$APP_DIR
        rsync -av --progress $1/ $TARGET_DIR/compute/app/$APP_DIR --exclude starter --exclude terraform.tfvars
    fi
    # Remove the build.sh if it is not done on the bastion
    if [ "$TF_VAR_build_host" != "bastion" ]; then
        rm $TARGET_DIR/compute/app/$APP_DIR/build.sh
    fi    
}
export -f build_rsync

# -- livelab_oci_config ------------------------------------------------------------

# Create a OCI Config for LiveLab (that does not support instance principal)
livelab_oci_config()
{
   if [ "$LIVELABS" != "" ]; then
     mkdir -p $HOME/.oci

     # OCI Config file
     cat > $HOME/.oci/config << EOF
[DEFAULT]
user=$TF_VAR_current_user_ocid
fingerprint=$FINGERPRINT
tenancy=$TF_VAR_tenancy_ocid
region=$TF_VAR_region
key_file=/home/opc/.oci/oci_api_key.pem
EOF
     echo "livelab_oci_config: .oci/config created"

     # oci_api_key.pem
     cat > $HOME/.oci/oci_api_key.pem << EOF
$OCI_API_KEY_PEM
OCI_API_KEY

EOF
    chmod 600 $HOME/.oci/config
    chmod 600 $HOME/.oci/oci_api_key.pem
  fi
}
export -f livelab_oci_config

# -- port_owner ------------------------------------------------------------
port_owner() {
    if command -v lsof >/dev/null 2>&1; then
        lsof -nP -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null || true
    elif command -v ss >/dev/null 2>&1; then
        ss -ltnp "sport = :$PORT" 2>/dev/null || true
    fi
}
export -f port_owner

# -- port_wait ------------------------------------------------------------
port_wait() {
    PORT=$1
    for attempt in {1..10}; do
        PORT_OWNER=$(port_owner)
        if [[ "$PORT_OWNER" == "" ]]; then
            break
        fi
        echo "Port $PORT is already in use. Waiting 5 seconds before starting FastAPI (attempt $attempt/10)."
        echo "$PORT_OWNER"
        sleep 5
    done

    PORT_OWNER=$(port_owner)
    if [[ "$PORT_OWNER" != "" ]]; then
        echo "ERROR: Port $PORT is still in use after 10 attempts." 
        echo "$PORT_OWNER"
        exit 1
    fi
}
export -f port_wait

# -- get_region_domain -----------------------------------------------------
get_region_domain() {
    local metadata_file=/tmp/instance.json
    local region_domain

    if curl --connect-timeout 1 --max-time 2 -fs \
        -H 'Authorization: Bearer Oracle' \
        -L http://169.254.169.254/opc/v2/instance/ \
        > "$metadata_file" \
        && region_domain=$(jq -er '.regionInfo.realmDomainComponent' "$metadata_file" 2>/dev/null); then
        export REGION_DOMAIN="$region_domain"
    else
        export REGION_DOMAIN=oraclecloud.com
    fi
}
export -f get_region_domain

# -- has_to_fill_variables --------------------------------------------------
has_to_fill_variables() {
    local variable

    for variable in $(compgen -v); do
        [ "$variable" = "BASH_EXECUTION_STRING" ] && continue
        if [ "${!variable}" = "__TO_FILL__" ]; then
            return 0
        fi
    done

    return 1
}
export -f has_to_fill_variables

# -- db_schema_get --------------------------------------------------
db_schema_get() {
    export DB_SCHEMA="$DB_USER"
    if [ "$TF_VAR_deploy_type" == "kubernetes" ]; then 
        if [ "$TF_VAR_db_type" == "autonomous" ]; then
            export DB_SCHEMA="${TF_VAR_prefix//-/_}"
        fi
    fi
    echo "DB_USER=$DB_USER"
    echo "DB_SCHEMA=$DB_SCHEMA"    
}
export -f db_schema_get

# -- db_schema_create -------------------------------------------------------
db_schema_create() {
    db_schema_get
    if [ "$DB_USER" != "$DB_SCHEMA" ]; then 
        cat > $TARGET_DIR/create_user.sql << EOF
        SET ECHO OFF
        SET VERIFY OFF
        WHENEVER SQLERROR EXIT SQL.SQLCODE
        create user if not exists &1 identified by "&2";
        grant connect, resource, unlimited tablespace to &1;
        exit 
EOF
        chmod 600 "$TARGET_DIR/create_user.sql"
        sqlplus -L -s "$DB_USER/$DB_PASSWORD@DB" "@$TARGET_DIR/create_user.sql" "$DB_SCHEMA" "$DB_PASSWORD"
    fi
}
export -f db_schema_create

# -- ocir_secret_manage -----------------------------------------------------
# Kubernetes image-pull secret used by deployment, bastion cron and operator commands.
# Credential-bearing payloads travel through stdin, never process arguments.
ocir_secret_manage() (
    set +x
    python3 "$OCI_STARTER_COMPUTE_DIR/ocir_secret_refresh.py" "$@"
)
export -f ocir_secret_manage

# -- ocir_refresh_run -----------------------------------------------------
ocir_refresh_run() (
    set +x
    local config="$1" state_dir
    state_dir=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["state_dir"])' "$config") || return 1
    umask 077
    mkdir -p "$state_dir" || return 1
    exec 9>"$state_dir/refresh.lock"
    flock -n 9 || return 0
    ocir_secret_manage refresh "$config"
)
export -f ocir_refresh_run

# -- ocir_refresh_install -----------------------------------------------------
# Executed on the bastion by the administrator setup hook.
ocir_refresh_install() (
    set -e
    local stage="$1" key="$2" runtime="/opt/oci-starter/ocir-refresh/$2"
    install_docker_tools
    command -v oci >/dev/null || curl -sL https://raw.githubusercontent.com/oracle/oci-cli/master/scripts/install/install.sh -o install.sh  ||
bash install.sh --accept-all-defaults --no-tty
    command -v flock >/dev/null
    command -v crontab >/dev/null
    sudo install -d -m 755 "$runtime"
    # Install the Python companion before activating the shell wrapper.
    sudo install -m 644 "$stage/ocir_secret_refresh.py" "$runtime/ocir_secret_refresh.py.next"
    sudo mv "$runtime/ocir_secret_refresh.py.next" "$runtime/ocir_secret_refresh.py"
    sudo install -m 644 "$stage/shared_compute.sh" "$runtime/shared_compute.sh.next"
    sudo mv "$runtime/shared_compute.sh.next" "$runtime/shared_compute.sh"
    sudo install -m 644 "$stage/config.json" "$runtime/config.json.next"
    sudo mv "$runtime/config.json.next" "$runtime/config.json"
    local cluster_id region
    cluster_id=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["cluster_id"])' "$stage/config.json")
    region=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["region"])' "$stage/config.json")
    # Generate from the bastion identity, as in k8s-demo, rather than adapting
    # another user's kubeconfig. Persist instance-principal auth context.
    timeout 45 oci ce cluster create-kubeconfig --cluster-id "$cluster_id" \
        --file "$stage/kubeconfig.generated" --region "$region" --token-version 2.0.0 \
        --kube-endpoint PRIVATE_ENDPOINT --auth instance_principal --with-auth-context
    sudo install -m 600 -o opc -g opc "$stage/kubeconfig.generated" "$runtime/kubeconfig"
    sudo install -d -m 700 -o opc -g opc "/var/lib/oci-starter/ocir-refresh/$key"
    sudo install -m 755 "$stage/run.sh" "$runtime/run.sh"
    # The first successful renewal is required before scheduling unattended work.
    timeout 240 bash "$runtime/run.sh"
    printf 'SHELL=/bin/bash\nPATH=/usr/local/bin:/usr/bin:/bin:/home/opc/bin\n*/20 * * * * opc /usr/bin/timeout 240 /bin/bash %s/run.sh >> /var/log/oci-starter-ocir-%s.log 2>&1\n@reboot opc /usr/bin/timeout 240 /bin/bash %s/run.sh >> /var/log/oci-starter-ocir-%s.log 2>&1\n' "$runtime" "$key" "$runtime" "$key" > "$stage/cron"
    sudo touch "/var/log/oci-starter-ocir-$key.log"
    sudo chown opc:opc "/var/log/oci-starter-ocir-$key.log"
    sudo chmod 600 "/var/log/oci-starter-ocir-$key.log"
    sudo install -m 644 "$stage/cron" "/etc/cron.d/oci-starter-ocir-$key"
    printf '/var/log/oci-starter-ocir-%s.log {\n weekly\n rotate 4\n maxsize 1M\n missingok\n notifempty\n su opc opc\n create 0600 opc opc\n}\n' "$key" > "$stage/logrotate"
    sudo install -m 644 "$stage/logrotate" "/etc/logrotate.d/oci-starter-ocir-$key"
    sudo systemctl enable --now crond
    echo "Registry refresh installed: every 20 minutes and at boot ($key)."
)
export -f ocir_refresh_install
