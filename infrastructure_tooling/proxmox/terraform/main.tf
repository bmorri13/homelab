terraform {
  required_version = ">= 1.10.0"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "0.123.1"
    }
  }
}

provider "proxmox" {
  endpoint  = var.proxmox_api_url
  api_token = "${var.proxmox_api_token_id}=${var.proxmox_api_token_secret}"
  insecure  = false
}

# Splunk Docker Compose MCP VM
module "splunk_docker_compose_mcp" {
  source = "./modules/proxmox-vm"

  vm_name        = "splunk-docker-compose-mcp"
  description    = "Terraform-managed Ubuntu 24.04 VM for Splunk, use ubuntu@<ip-address> to login"
  tags           = ["terraform", "ubuntu", "splunk"]
  target_node    = coalesce(var.target_node_splunk, var.target_node)
  template_vm_id = 9002
  cores          = 8
  memory         = 4096
  disk_size      = "300"

  # Shared configuration
  disk_storage   = var.disk_storage
  network_bridge = var.network_bridge
  dns_servers    = var.dns_servers
  dns_domain     = var.dns_domain
  vm_username    = "ubuntu"
  vm_password    = var.vm_password
}

# GitHub Action Runner VM
module "github_action_runner" {
  source = "./modules/proxmox-vm"

  vm_name        = "github-action-runner"
  description    = "Terraform-managed Ubuntu 24.04 VM for GitHub Actions, use ubuntu@<ip-address> to login"
  tags           = ["terraform", "ubuntu", "github-runner"]
  target_node    = coalesce(var.target_node_github_runner, var.target_node)
  template_vm_id = 9002
  cores          = 2
  memory         = 4092
  disk_size      = "50"

  # Shared configuration
  disk_storage   = var.disk_storage
  network_bridge = var.network_bridge
  dns_servers    = var.dns_servers
  dns_domain     = var.dns_domain
  vm_username    = "ubuntu"
  vm_password    = var.vm_password
}

# Docker Compose 02 VM
module "monitoring_docker_compose_02" {
  source = "./modules/proxmox-vm"

  vm_name        = "docker-compose-02"
  description    = "Terraform-managed Ubuntu 24.04 VM for docker-compose, use ubuntu@<ip-address> to login"
  tags           = ["terraform", "ubuntu", "docker-compose"]
  target_node    = coalesce(var.target_node_docker_compose_02, var.target_node)
  template_vm_id = 9000
  cores          = 2
  memory         = 4092
  disk_size      = "500"

  # Shared configuration
  disk_storage   = var.disk_storage
  network_bridge = var.network_bridge
  dns_servers    = var.dns_servers
  dns_domain     = var.dns_domain
  vm_username    = "ubuntu"
  vm_password    = var.vm_password
}

# Monitoring Docker Compose VM on proxmox2
module "docker_compose_03" {
  source = "./modules/proxmox-vm"

  vm_name        = "docker-compose-03"
  description    = "Terraform-managed Ubuntu 24.04 VM for monitoring on proxmox2, use ubuntu@<ip-address> to login"
  tags           = ["terraform", "ubuntu", "monitoring"]
  target_node    = "proxmox2"
  template_vm_id = 9001
  cores          = 2
  memory         = 4092
  disk_size      = "250"

  # Shared configuration
  disk_storage   = var.disk_storage
  network_bridge = var.network_bridge
  dns_servers    = var.dns_servers
  dns_domain     = var.dns_domain
  vm_username    = "ubuntu"
  vm_password    = var.vm_password
}

# OpenClaw Claude 01 VM on proxmox2
module "openclaw_claude_01" {
  source = "./modules/proxmox-vm"

  vm_name        = "openclaw-claude-01"
  description    = "Terraform-managed Ubuntu 24.04 VM for OpenClaw Claude on proxmox2"
  tags           = ["terraform", "ubuntu", "openclaw-claude"]
  target_node    = "proxmox2"
  template_vm_id = 9001
  cores          = 2
  memory         = 4092
  disk_size      = "250"

  # Shared configuration
  disk_storage   = var.disk_storage
  network_bridge = var.network_bridge
  dns_servers    = var.dns_servers
  dns_domain     = var.dns_domain
  vm_username    = "ubuntu"
  vm_password    = var.vm_password
}

# Ubuntu Desktop 01 VM on proxmox2
module "ubuntu_desktop_01" {
  source = "./modules/proxmox-vm"

  vm_name        = "ubuntu-desktop-01"
  description    = "Terraform-managed Ubuntu 24.04 Desktop VM on proxmox2"
  tags           = ["terraform", "ubuntu", "desktop"]
  target_node    = "proxmox2"
  template_vm_id = 9004
  cores          = 2
  memory         = 6144
  disk_size      = "50"

  # Shared configuration
  disk_storage   = var.disk_storage
  network_bridge = var.network_bridge
  dns_servers    = var.dns_servers
  dns_domain     = var.dns_domain
  vm_username    = "ubuntu"
  vm_password    = var.vm_password
}

# Security Tooling VM on proxmox3
module "security_tooling_01" {
  source = "./modules/proxmox-vm"

  vm_name        = "security-tooling-01"
  description    = "Terraform-managed Ubuntu 24.04 VM for security tooling and the Splunk homelab logging stack on proxmox3"
  tags           = ["terraform", "ubuntu", "security", "splunk"]
  target_node    = "proxmox3"
  template_vm_id = 9005
  cores          = 8
  memory         = 16384
  disk_size      = "600" # grow-only; extend the guest fs after apply (see monitoring_stack/splunk/README.md)

  # Shared configuration
  disk_storage   = var.disk_storage
  network_bridge = var.network_bridge
  dns_servers    = var.dns_servers
  dns_domain     = var.dns_domain
  vm_username    = "ubuntu"
  vm_password    = var.vm_password
}

# K3s 01 VM on proxmox3
module "k3s_01" {
  source = "./modules/proxmox-vm"

  vm_name        = "k3s-01"
  description    = "Terraform-managed Ubuntu 24.04 VM for k3s cluster node on proxmox3"
  tags           = ["terraform", "ubuntu", "k3s"]
  target_node    = "proxmox3"
  template_vm_id = 9005
  cores          = 12
  memory         = 16384
  disk_size      = "300"

  # Shared configuration
  disk_storage   = var.disk_storage
  network_bridge = var.network_bridge
  dns_servers    = var.dns_servers
  dns_domain     = var.dns_domain
  vm_username    = "ubuntu"
  vm_password    = var.vm_password
}

# SIEM Agent Test VM on proxmox3
module "siem_agent_test_vm" {
  source = "./modules/proxmox-vm"

  vm_name        = "siem-agent-test-vm"
  description    = "Terraform-managed Ubuntu 24.04 VM for SIEM agent testing on proxmox3"
  tags           = ["terraform", "ubuntu", "siem"]
  target_node    = "proxmox3"
  template_vm_id = 9005
  cores          = 8
  memory         = 24576
  disk_size      = "250"

  # Parked: the lab is idle and proxmox3's RAM can't hold every VM at full size.
  # Set both to true to bring it back, after checking the node has 24 GB free.
  started = false
  on_boot = false

  # Shared configuration
  disk_storage   = var.disk_storage
  network_bridge = var.network_bridge
  dns_servers    = var.dns_servers
  dns_domain     = var.dns_domain
  vm_username    = "ubuntu"
  vm_password    = var.vm_password
}

# Hyperliquid trading bot VM on proxmox3
module "hl_bot_01" {
  source = "./modules/proxmox-vm"

  vm_name        = "hl-bot-01"
  description    = "Terraform-managed Ubuntu 24.04 VM for the Hyperliquid trading bot (gluetun/Mullvad + bot compose stack)"
  tags           = ["terraform", "ubuntu", "trading-bot"]
  target_node    = "proxmox3"
  template_vm_id = 9005
  cores          = 2
  memory         = 4096
  disk_size      = "50"

  # Shared configuration
  disk_storage   = var.disk_storage
  network_bridge = var.network_bridge
  dns_servers    = var.dns_servers
  dns_domain     = var.dns_domain
  vm_username    = "ubuntu"
  vm_password    = var.vm_password
}
