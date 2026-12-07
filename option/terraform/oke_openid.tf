# OCI IAM Identity Domains application for OKE Gateway SSO.
# This is deliberately conditional so existing deployments are unchanged until
# OCI IAM Identity Domains SSO. Terraform creates the OIDC client and session
# cookie secret when this is enabled.

variable "oci_sso_extra_redirect_uris" {
  type    = list(string)
  default = []
}
variable "oci_sso_extra_logout_uris" {
  type    = list(string)
  default = []
}

resource "oci_identity_domains_app" "starter_confidential_app" {
  active                  = "true"
  all_url_schemes_allowed = "false"
  allow_access_control    = "false"
  allowed_grants          = ["client_credentials", "authorization_code", "refresh_token"]
  allowed_operations      = ["introspect"]

  attr_rendering_metadata {
    name    = "aliasApps"
    section = ""
    visible = "false"
    widget  = ""
  }

  based_on_template {
    value         = "CustomWebAppTemplateId"
    well_known_id = "CustomWebAppTemplateId"
  }

  client_ip_checking       = "anywhere"
  client_type              = "confidential"
  delegated_service_names  = []
  display_name             = "${var.prefix}-oke-sso"
  idcs_endpoint            = trimsuffix(local.local_idcs_url, "/")
  is_alias_app             = "false"
  is_enterprise_app        = "false"
  is_kerberos_realm        = "false"
  is_login_target          = "true"
  is_mobile_target         = "false"
  is_oauth_client          = "true"
  is_oauth_resource        = "false"
  is_saml_service_provider = "false"
  is_unmanaged_app         = "false"
  is_web_tier_policy       = "false"
  login_mechanism          = "OIDC"
  logout_uri               = "${local.sso_origin}/"
  post_logout_redirect_uris = distinct(concat([
    "${local.sso_origin}/"], var.oci_sso_extra_logout_uris))
  redirect_uris = distinct(concat([
    "${local.sso_origin}/oauth2/callback",
    "${local.sso_origin}/agentFactory/callback"
  ], var.oci_sso_extra_redirect_uris))
  schemas         = ["urn:ietf:params:scim:schemas:oracle:idcs:App"]
  show_in_my_apps = "false"
  trust_scope     = "Account"

  lifecycle {
    ignore_changes = [schemas]
    precondition {
      condition     = var.dns_name != null && var.dns_name != ""
      error_message = "dns_name is required"
    }
  }
}

# oauth2-proxy requires URL-safe base64 that decodes to 16, 24, or 32 bytes.
# random_id.b64_url provides a URL-safe encoding of 32 random bytes.
resource "random_id" "starter_oci_sso_cookie" {
  byte_length = 32
}

locals {
  open_webui_hostname = coalesce(var.open_webui_hostname, "open-webui.${trimprefix(coalesce(var.dns_name, "localhost"), "www.")}")
  sso_origin          = "https://${coalesce(var.dns_name, "localhost")}"
  openid_client_id = oci_identity_domains_app.starter_confidential_app.name
  openid_client_secret = oci_identity_domains_app.starter_confidential_app.client_secret
  openid_cookie_secret = random_id.starter_oci_sso_cookie.b64_url
  local_oci_sso_client_id_b64 = nonsensitive(base64encode(local.openid_client_id))
  local_oci_sso_client_secret_b64 = nonsensitive(base64encode(local.openid_client_secret))
  local_oci_sso_cookie_secret_b64 = nonsensitive(base64encode(local.openid_cookie_secret))
}
