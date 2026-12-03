# --- Internal TLS: private CA + one server cert for Argus-internal hops ----
# ClickHouse native 9440 (clients + replica <-> replica), internal OTLP
# (collectors -> gateway, gateway -> SigNoz collector). No cert-manager in the
# clusters, so Terraform signs and writes to Key Vault; CSI syncs Secret
# argus-tls (tls.crt, tls.key, ca.crt). Renewal happens on `terraform apply`
# once the cert is within `early_renewal_hours` of expiry: apply at least
# monthly (runbook). Rotate the CA: -replace=module.argus.tls_private_key.ca

resource "tls_private_key" "ca" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

resource "tls_self_signed_cert" "ca" {
  private_key_pem       = tls_private_key.ca.private_key_pem
  is_ca_certificate     = true
  validity_period_hours = 87600 # 10y
  allowed_uses          = ["cert_signing", "crl_signing"]
  subject {
    common_name  = "argus-${var.env}-internal-ca"
    organization = "Argus"
  }
}

resource "tls_private_key" "internal" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

locals {
  ns = var.namespace
  internal_dns_names = concat(
    ["*.${local.ns}.svc.cluster.local", "*.${local.ns}.svc", "*.${local.ns}", "localhost"],
    # ClickHouse replicas by short name (cluster alias <host>)
    [for i in range(var.tls_max_clickhouse_replicas) : "chi-argus-clickhouse-argus-cluster-0-${i}"],
  )
}

resource "tls_cert_request" "internal" {
  private_key_pem = tls_private_key.internal.private_key_pem
  dns_names       = local.internal_dns_names
  subject {
    common_name  = "argus-${var.env}-internal"
    organization = "Argus"
  }
}

resource "tls_locally_signed_cert" "internal" {
  cert_request_pem      = tls_cert_request.internal.cert_request_pem
  ca_private_key_pem    = tls_private_key.ca.private_key_pem
  ca_cert_pem           = tls_self_signed_cert.ca.cert_pem
  validity_period_hours = 17520 # 2y
  early_renewal_hours   = 1440  # re-issue on apply within 60d of expiry
  allowed_uses          = ["digital_signature", "key_encipherment", "server_auth", "client_auth"]
}
