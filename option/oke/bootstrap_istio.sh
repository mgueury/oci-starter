#!/usr/bin/env bash
# Sourced by config_oke.sh with the OCI Starter environment already loaded.
# customizeConfigMap=true preserves ConfigMaps but does not seed a fresh install.
if ! kubectl get configmap istio -n istio-system >/dev/null 2>&1 ||
   ! kubectl get configmap istio-sidecar-injector -n istio-system >/dev/null 2>&1; then
    echo "Bootstrapping missing Istio ConfigMaps"
    ISTIO_BACKUP="$TARGET_OKE/istio-before-bootstrap.json"
    kubectl get configmap istio -n istio-system -o json --ignore-not-found > "$ISTIO_BACKUP"
    exit_on_error "Back up existing Istio mesh configuration"
    ISTIO_ADDON_CONFIG=$(oci ce cluster get-addon --cluster-id "$OKE_OCID" --addon-name Istio | jq -c '.data.configurations')
    exit_on_error "Read Istio add-on configuration"
    ISTIO_BOOTSTRAP_CONFIG=$(printf '%s' "$ISTIO_ADDON_CONFIG" | jq -c '
        map(select(.key != "customizeConfigMap")) + [{key:"customizeConfigMap",value:"false"}]')
    exit_on_error "Prepare Istio bootstrap configuration"
    oci ce cluster update-addon --cluster-id "$OKE_OCID" --addon-name Istio \
        --configurations "$ISTIO_BOOTSTRAP_CONFIG" --force \
        --wait-for-state SUCCEEDED --max-wait-seconds 900
    exit_on_error "Seed default Istio ConfigMaps"
    kubectl get configmap istio istio-sidecar-injector -n istio-system
    exit_on_error "Verify Istio ConfigMaps exist"

    # Resume operator-managed configuration only after both defaults exist.
    oci ce cluster update-addon --cluster-id "$OKE_OCID" --addon-name Istio \
        --configurations "$ISTIO_ADDON_CONFIG" --force \
        --wait-for-state SUCCEEDED --max-wait-seconds 900
    exit_on_error "Restore Istio add-on configuration"
    if [ -s "$ISTIO_BACKUP" ]; then
        jq '{data:.data}' "$ISTIO_BACKUP" > "$TARGET_OKE/istio-restore-patch.json"
        exit_on_error "Prepare Istio mesh configuration restore"
        kubectl patch configmap istio -n istio-system --type merge \
            --patch-file "$TARGET_OKE/istio-restore-patch.json"
        exit_on_error "Restore existing Istio mesh configuration"
    fi
    kubectl rollout restart deployment/istiod -n istio-system
    exit_on_error "Reload Istio gateway templates"
fi
