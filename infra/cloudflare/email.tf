locals {
  sleeves_email = "${var.email_local_part}@${data.cloudflare_zone.cacheandbuffercom.name}"
}

resource "cloudflare_email_routing_settings" "cacheandbuffercom" {
  zone_id = data.cloudflare_zone.cacheandbuffercom.zone_id
}

resource "cloudflare_email_routing_dns" "cacheandbuffercom" {
  zone_id = data.cloudflare_zone.cacheandbuffercom.zone_id

  depends_on = [cloudflare_email_routing_settings.cacheandbuffercom]
}

resource "cloudflare_email_routing_address" "sleeves_destination" {
  account_id = local.account_id
  email      = var.email_destination_address
}

resource "cloudflare_email_routing_rule" "sleeves" {
  zone_id  = data.cloudflare_zone.cacheandbuffercom.zone_id
  name     = "Forward ${local.sleeves_email}"
  enabled  = true
  priority = 0

  matchers = [
    {
      type  = "literal"
      field = "to"
      value = local.sleeves_email
    }
  ]

  actions = [
    {
      type  = "forward"
      value = [cloudflare_email_routing_address.sleeves_destination.email]
    }
  ]

  depends_on = [cloudflare_email_routing_dns.cacheandbuffercom]
}

resource "cloudflare_email_routing_catch_all" "cacheandbuffercom" {
  zone_id = data.cloudflare_zone.cacheandbuffercom.zone_id
  name    = "Drop unmatched addresses"
  enabled = true

  matchers = [
    {
      type = "all"
    }
  ]

  actions = [
    {
      type = "drop"
    }
  ]

  depends_on = [cloudflare_email_routing_dns.cacheandbuffercom]
}
