variable "zone_id" {
  description = "Cloudflare DNS Zone ID for cacheandbuffer.com"
  type        = string
}

variable "project_name" {
  description = "Cloudflare Pages project name"
  type        = string
  default     = "sleeves-web"
}

variable "subdomain" {
  description = "Subdomain label for Sleeves site"
  type        = string
  default     = "sleeves"
}

variable "email_local_part" {
  description = "Local part of the Sleeves inbound email address (e.g. sleeves -> sleeves@cacheandbuffer.com)"
  type        = string
  default     = "sleeves"
}

variable "email_destination_address" {
  description = "Destination email address where inbound mail to sleeves@cacheandbuffer.com is forwarded"
  type        = string
  sensitive   = true
}
