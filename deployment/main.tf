terraform {
  required_version = ">= 1.0"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.23"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.11"
    }
  }
}

provider "azurerm" {
  features {}
  subscription_id = "cc45b55a-9d72-4ba7-9171-c12908f4d210"
}

provider "kubernetes" {
  host                   = azurerm_kubernetes_cluster.main.kube_config.0.host
  client_certificate     = base64decode(azurerm_kubernetes_cluster.main.kube_config.0.client_certificate)
  client_key             = base64decode(azurerm_kubernetes_cluster.main.kube_config.0.client_key)
  cluster_ca_certificate = base64decode(azurerm_kubernetes_cluster.main.kube_config.0.cluster_ca_certificate)
}

provider "helm" {
    

}

# --- Resource Group ---
resource "azurerm_resource_group" "aks" {
  name     = "rg-cloud-course-aks"
  location = "North Europe"
}

# --- Virtual Network and Subnets ---
resource "azurerm_virtual_network" "main" {
  name                = "vnet-lumen-staging"
  address_space       = ["10.0.0.0/16"]
  location            = azurerm_resource_group.aks.location
  resource_group_name = azurerm_resource_group.aks.name
}

resource "azurerm_subnet" "aks" {
  name                 = "snet-aks"
  resource_group_name  = azurerm_resource_group.aks.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.0.1.0/24"]
}


# --- AKS Cluster ---
resource "azurerm_kubernetes_cluster" "main" {
  name                = "lumen-staging"
  location            = azurerm_resource_group.aks.location
  resource_group_name = azurerm_resource_group.aks.name
  dns_prefix          = "staging"
  kubernetes_version  = "1.32.0"

  default_node_pool {
    name       = "default"
    node_count = 2
    vm_size    = "Standard_D2s_v3"
  }

  identity {
    type = "SystemAssigned"
  }

  network_profile {
    network_plugin     = "azure"
    network_policy     = "cilium"
    network_data_plane = "cilium"
  }

  key_vault_secrets_provider {
    secret_rotation_enabled = false
  }
}

# --- Key Vault ---
data "azurerm_client_config" "current" {}

resource "azurerm_key_vault" "lumen_vault" {
  name                        = "kv-lumen-staging"
  location                    = azurerm_resource_group.aks.location
  resource_group_name         = azurerm_resource_group.aks.name
  tenant_id                   = data.azurerm_client_config.current.tenant_id
  sku_name                    = "standard"
  soft_delete_retention_days   = 7
  purge_protection_enabled    = false
  rbac_authorization_enabled  = true
  depends_on                  = [azurerm_kubernetes_cluster.main]
}

# Assign Key Vault Secrets Officer to the Terraform service principal
resource "azurerm_role_assignment" "kv_secrets_officer" {
  scope                = azurerm_key_vault.lumen_vault.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

# Wait for propagation (optional but recommended)
resource "time_sleep" "wait_for_rbac" {
  depends_on = [azurerm_role_assignment.kv_secrets_officer]
  create_duration = "2m"
}

# Now create secrets
resource "azurerm_key_vault_secret" "keycloak_admin_password" {
  name         = "keycloak-admin-password"
  value        = random_password.keycloak_admin_password.result
  key_vault_id = azurerm_key_vault.lumen_vault.id
  depends_on   = [time_sleep.wait_for_rbac]
}

resource "azurerm_role_assignment" "kv_admin" {
  scope                = azurerm_key_vault.lumen_vault.id
  role_definition_name = "Key Vault Administrator"
  principal_id         = data.azurerm_client_config.current.object_id
}

resource "azurerm_role_assignment" "aks_keyvault_secrets_provider" {
  scope                = azurerm_key_vault.lumen_vault.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_kubernetes_cluster.main.key_vault_secrets_provider[0].secret_identity[0].object_id
}

# --- PostgreSQL Flexible Server ---
resource "random_password" "postgres_admin_password" {
  length  = 32
  special = false
  lifecycle {
    ignore_changes = all
  }
}




# --- Keycloak Helm Chart ---
resource "random_password" "keycloak_admin_password" {
  length  = 32
  special = false
  lifecycle {
    ignore_changes = all
  }
}

resource "random_password" "keycloak_client_secret" {
  length  = 32
  special = false
  lifecycle {
    ignore_changes = all
  }
}


resource "azurerm_key_vault_secret" "keycloak_client_secret" {
  name         = "keycloak-client-secret"
  value        = random_password.keycloak_client_secret.result
  key_vault_id = azurerm_key_vault.lumen_vault.id
}

resource "helm_release" "keycloak" {
  name       = "keycloak"
  repository = "https://charts.bitnami.com/bitnami"
  chart      = "keycloak"
  namespace  = "default"
  version    = "17.0.0"

  values = [
    yamlencode({
      auth = {
        adminUser     = "admin"
        adminPassword = azurerm_key_vault_secret.keycloak_admin_password.value
      }
    })
  ]

  depends_on = [
    azurerm_kubernetes_cluster.main,
  ]
}

# --- Lumen Database Secrets ---
resource "random_password" "lumen_db_password" {
  length  = 32
  special = false
  lifecycle {
    ignore_changes = all
  }
}

resource "azurerm_key_vault_secret" "lumen_db_user" {
  name         = "lumen-db-user"
  value        = "app"
  key_vault_id = azurerm_key_vault.lumen_vault.id
}

resource "azurerm_key_vault_secret" "lumen_db_password" {
  name         = "lumen-db-password"
  value        = random_password.lumen_db_password.result
  key_vault_id = azurerm_key_vault.lumen_vault.id
}

# --- Kubernetes Secret for Lumen API ---
resource "kubernetes_secret" "lumen_api_secret" {
  metadata {
    name      = "lumen-api-secret"
    namespace = "default"
  }

  data = {
    KEYCLOAK_ADMIN_PASSWORD = azurerm_key_vault_secret.keycloak_admin_password.value
    KEYCLOAK_CLIENT_SECRET  = azurerm_key_vault_secret.keycloak_client_secret.value
  }

  type = "Opaque"
}

# --- Flux GitOps (unchanged from your original) ---
resource "azurerm_kubernetes_cluster_extension" "flux" {
  name           = "lumen-flux"
  cluster_id     = azurerm_kubernetes_cluster.main.id
  extension_type = "microsoft.flux"
}

resource "azurerm_kubernetes_flux_configuration" "main" {
  name       = "lumen-system"
  cluster_id = azurerm_kubernetes_cluster.main.id
  namespace  = "flux-system"

  git_repository {
    url             = "ssh://git@github.com/Flippo13/lumen-gitops.git"
    reference_type  = "branch"
    reference_value = "main"
    ssh_private_key_base64 = base64encode(file("~/.ssh/lumen"))
  }

  kustomizations {
    name                       = "infra-controllers"
    path                       = "./infrastructure/controllers/staging"
    sync_interval_in_seconds   = 300
    garbage_collection_enabled = true
  }

  kustomizations {
    name                       = "infra-configs"
    path                       = "./infrastructure/configs/staging"
    sync_interval_in_seconds   = 300
    depends_on                 = ["infra-controllers"]
    garbage_collection_enabled = true
  }

  kustomizations {
    name                       = "apps"
    path                       = "./apps/staging"
    sync_interval_in_seconds   = 300
    depends_on                 = ["infra-configs"]
    garbage_collection_enabled = true
  }

  scope = "cluster"
  depends_on = [azurerm_kubernetes_cluster_extension.flux]
}

# --- Outputs ---
output "aks_cluster_name" {
  value = azurerm_kubernetes_cluster.main.name
}

output "key_vault_name" {
  value = azurerm_key_vault.lumen_vault.name
}

output "key_vault_uri" {
  value = azurerm_key_vault.lumen_vault.vault_uri
}

