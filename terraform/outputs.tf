# Save as endpoints.<region>.env, which Docker Compose passes to that region's gateway
output "endpoints" {
  value = <<-EOT
    KONG_CLUSTER_CONTROL_PLANE=${local.control_plane}:443
    KONG_CLUSTER_SERVER_NAME=${local.control_plane}
    KONG_CLUSTER_TELEMETRY_ENDPOINT=${local.telemetry}:443
    KONG_CLUSTER_TELEMETRY_SERVER_NAME=${local.telemetry}
  EOT
}

locals {
  control_plane = trimsuffix(trimprefix(konnect_ai_gateway.main.endpoints.configuration, "https://"), ":443")
  telemetry     = trimsuffix(trimprefix(konnect_ai_gateway.main.endpoints.telemetry, "https://"), ":443")
}
