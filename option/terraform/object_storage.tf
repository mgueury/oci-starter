#-- Object Storage ----------------------------------------------------------

# Object Storage
variable "namespace" {
  description = "OCI Object Storage Namespace"
}

resource "oci_objectstorage_bucket" "starter_bucket" {
  compartment_id = local.lz_serv_cmp_ocid
  namespace      = var.namespace
  name           = "${var.prefix}-public-bucket"
  object_events_enabled = true

  freeform_tags = local.freeform_tags
}

resource "oci_objectstorage_preauthrequest" "starter_bucket_preauth" {
  namespace             = oci_objectstorage_bucket.starter_bucket.namespace
  bucket                = oci_objectstorage_bucket.starter_bucket.name
  name                  = "${var.prefix}-preauth-ui-read"
  access_type           = "AnyObjectRead"
  bucket_listing_action = "Deny"
  # Fixed expiry avoids replacing the PAR on every Terraform apply.
  time_expires = "2049-12-31T00:00:00Z"
}

locals {
  bucket_url = sensitive("https://objectstorage.${var.region}.oraclecloud.com${trimsuffix(oci_objectstorage_preauthrequest.starter_bucket_preauth.access_uri, "/")}")
}

