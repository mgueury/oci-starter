#!/usr/bin/env bash
SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
. $SCRIPT_DIR/../starter.sh env -no-auto -silent
. $BIN_DIR/build_common.sh
cd $SCRIPT_DIR/..
title "Config OKE"

export TARGET_OKE=$TARGET_DIR/oke
mkdir -p $TARGET_OKE

# A kubeconfig only records access; it does not mean configuration succeeded.
if [ ! -f "$KUBECONFIG" ]; then
    create_kubeconfig
    exit_on_error "Create kubeconfig"
fi

if ! kubectl get deployment istiod -n istio-system >/dev/null 2>&1; then
    kubectl apply -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.2.0/standard-install.yaml
    exit_on_error "Install Gateway API CRDs"
    oci ce cluster install-addon --addon-name Istio --cluster-id "$OKE_OCID" --from-json file://src/oke/istio_addon.json
    exit_on_error "Install Istio add-on"
fi

# Seed missing OCI-managed ConfigMaps before preserving customizations.
. "$PROJECT_DIR/src/oke/bootstrap_istio.sh"
kubectl rollout status deployment/istiod -n istio-system --timeout=300s
exit_on_error "Wait for Istiod readiness"

cp src/oke/gateway.yaml "$TARGET_OKE/gateway.yaml"
file_replace_variables "$TARGET_OKE/gateway.yaml"
kubectl apply -f "$TARGET_OKE/gateway.yaml"
exit_on_error "Apply Gateway"

# HTTPS references are unresolved until cert-manager issues the certificates.
# Wait for the public address first so DNS and HTTP-01 can be configured.
echo "Waiting for Gateway public address..."
if ! kubectl wait --for=jsonpath='{.status.addresses[0].value}' gateway/oke-gateway -n gateway --timeout=600s; then
    kubectl describe gateway oke-gateway -n gateway
    kubectl get events -n gateway --sort-by=.lastTimestamp
    error_exit "Gateway public address was not assigned"
fi
unset TF_VAR_gateway_ip
oke_get_gateway_ip
[[ "$TF_VAR_gateway_ip" != "" ]] || error_exit "Gateway IP is missing"
echo "Gateway ready: $TF_VAR_gateway_ip"

# Publish the Gateway address before HTTP-01 certificate validation.
if [[ "${TF_VAR_dns_name:-}" != "" ]] && [[ "${TF_VAR_dns_zone_name:-}" != "" ]]; then
    command -v dig >/dev/null 2>&1 || error_exit "dig is required to check public DNS propagation"

    # dns_other_names is a JSON-compatible, single-line list in terraform.tfvars.
    DNS_NAMES=$(jq -n --arg primary "$TF_VAR_dns_name" \
        --argjson others "${TF_VAR_dns_other_names:-[]}" '
        if ($others | type) != "array" then error("dns_other_names must be a list")
        else [$primary] + $others | unique |
            if all(.[]; type == "string" and test("^[A-Za-z0-9][A-Za-z0-9.-]*$"))
            then . else error("Invalid DNS hostname") end
        end')
    exit_on_error "Read Gateway DNS hostnames"

    while IFS= read -r DNS_NAME; do
        DNS_MARKER="$TARGET_DIR/dns_${DNS_NAME}_created"
        DNS_STATE="$TF_VAR_dns_zone_name $TF_VAR_gateway_ip"
        if [ -f "$DNS_MARKER" ] && [ "$(cat "$DNS_MARKER")" = "$DNS_STATE" ]; then
            echo "Skipping DNS record already created: $DNS_NAME"
        else
            DNS_ITEMS=$(jq -nc \
                --arg domain "$DNS_NAME" \
                --arg ip "$TF_VAR_gateway_ip" \
                '[{domain:$domain, rdata:$ip, rtype:"A", ttl:60}]')
            exit_on_error "Prepare Gateway DNS record"
            oci dns record rrset update \
                --zone-name-or-id "$TF_VAR_dns_zone_name" \
                --scope GLOBAL \
                --domain "$DNS_NAME" \
                --rtype A \
                --items "$DNS_ITEMS" \
                --force
            exit_on_error "Publish Gateway DNS record: $DNS_NAME"
            # Record successful creation even if the propagation wait later fails.
            printf '%s\n' "$DNS_STATE" > "$DNS_MARKER"
            exit_on_error "Mark Gateway DNS record as created"
        fi

        echo "Waiting for public DNS: $DNS_NAME -> $TF_VAR_gateway_ip"
        DNS_DEADLINE=$((SECONDS + 1800))
        # Corporate networks may block direct queries to public resolvers.
        until dig +short +time=2 +tries=1 "$DNS_NAME" A | grep -Fxq -- "$TF_VAR_gateway_ip" ||
              dig @1.1.1.1 +short +time=2 +tries=1 "$DNS_NAME" A | grep -Fxq -- "$TF_VAR_gateway_ip" ||
              dig @8.8.8.8 +short +time=2 +tries=1 "$DNS_NAME" A | grep -Fxq -- "$TF_VAR_gateway_ip"; do
            [ "$SECONDS" -lt "$DNS_DEADLINE" ] || error_exit "Public DNS did not resolve to the Gateway IP within 1800 seconds; retry after DNS caches expire"
            sleep 5
        done
    done < <(printf '%s' "$DNS_NAMES" | jq -r '.[]')
fi

if [ "${TF_VAR_tls}" == "new_http_01" ]; then
    # The OKE CertManager add-on installs cert-manager with Gateway API support
    # disabled. Enable it so HTTP-01 challenges can use the Istio Gateway above.
    if ! kubectl get deployment cert-manager -n cert-manager -o jsonpath='{.spec.template.spec.containers[0].args[*]}' | grep -q -- '--enable-gateway-api'; then
        kubectl patch deployment cert-manager -n cert-manager --type=json \
            -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--enable-gateway-api=true"}]'
        exit_on_error "Enable cert-manager Gateway API"
        kubectl rollout status deployment/cert-manager -n cert-manager --timeout=180s
        exit_on_error "Restart cert-manager with Gateway API enabled"
    fi
    cp src/oke/tls/gateway-tls.yaml ${TARGET_OKE}/gateway-tls.yaml
    file_replace_variables "${TARGET_OKE}/gateway-tls.yaml"
    kubectl apply -f ${TARGET_OKE}/gateway-tls.yaml
    exit_on_error "Apply OKE TLS resources"

fi

# Match the Terraform switch that creates the OIDC client and credentials.
# Authentication must not depend on the certificate provisioning method.
if [ -f "src/terraform/oke_openid.tf" ]; then
    "$BIN_DIR/config_oke_sso.sh"
    exit_on_error "Configure OCI SSO for OKE Gateway"
fi

(
    set -e
    env_file="$TARGET_DIR/tf_env.sh"
    env_tmp=$(mktemp "$env_file.XXXXXX")
    trap 'rm -f "$env_tmp"' EXIT
    if [ -f "$env_file" ]; then
        cp -p "$env_file" "$env_tmp"
        awk '!/^[[:space:]]*(export[[:space:]]+)?TF_VAR_gateway_ip=/' "$env_file" > "$env_tmp"
    fi
    printf 'export TF_VAR_gateway_ip=%q\n' "$TF_VAR_gateway_ip" >> "$env_tmp"
    mv -f "$env_tmp" "$env_file"
)
exit_on_error "Save Gateway IP"

# Create secrets
k8s_create_db_secret

# Create ocirsecret with DOCKER_TOKEN 
case ",${TF_VAR_terraform_common:-}," in
    *,oke,*) bash "$BIN_DIR/config_oke_ocir_refresher.sh" || exit $? ;;
    *) k8s_create_ocirsecret || exit $? ;;
esac

# TF_ENV
export_to_configmap tf_env.sh
