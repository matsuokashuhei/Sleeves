output "pages_project_name" {
  description = "Cloudflare Pages project name"
  value       = cloudflare_pages_project.sleeves.name
}

output "pages_subdomain" {
  description = "Default Cloudflare Pages subdomain (*.pages.dev)"
  value       = cloudflare_pages_project.sleeves.subdomain
}

output "custom_domain_url" {
  description = "Production custom domain URL"
  value       = "https://${cloudflare_pages_domain.sleeves.name}"
}

output "sleeves_email_address" {
  description = "Inbound email address managed by Cloudflare Email Routing"
  value       = local.sleeves_email
}

output "email_routing_status" {
  description = "Cloudflare Email Routing status for cacheandbuffer.com"
  value       = cloudflare_email_routing_settings.cacheandbuffercom.status
}
