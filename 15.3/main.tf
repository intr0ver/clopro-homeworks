terraform {
  required_providers {
    yandex = {
      source = "yandex-cloud/yandex"
    }
  }
  required_version = ">= 0.13"
}

provider "yandex" {
  zone      = var.zone
  cloud_id  = var.cloud_id
  folder_id = var.folder_id
  token     = var.token
}

# ============================================================
# Сеть
# ============================================================
resource "yandex_vpc_network" "network" {
  name = "lamp-network"
}

resource "yandex_vpc_subnet" "public" {
  name           = "public-subnet"
  zone           = var.zone
  network_id     = yandex_vpc_network.network.id
  v4_cidr_blocks = ["10.0.1.0/24"]
}

# ============================================================
# Сервисный аккаунт + ПОЛНЫЕ права
# ============================================================
resource "yandex_iam_service_account" "sa" {
  name = "storage-sa"
}

# storage.admin — полные права на Object Storage, включая управление ACL
resource "yandex_resourcemanager_folder_iam_member" "sa_storage_admin" {
  folder_id = var.folder_id
  role      = "storage.admin"
  member    = "serviceAccount:${yandex_iam_service_account.sa.id}"
}

# editor — права на остальные ресурсы каталога (VPC, Compute и т.д.)
resource "yandex_resourcemanager_folder_iam_member" "sa_editor" {
  folder_id = var.folder_id
  role      = "editor"
  member    = "serviceAccount:${yandex_iam_service_account.sa.id}"
}

# право самому SA быть привязанным к ВМ
resource "yandex_iam_service_account_iam_member" "sa_self_user" {
  service_account_id = yandex_iam_service_account.sa.id
  role               = "iam.serviceAccounts.user"
  member             = "serviceAccount:${yandex_iam_service_account.sa.id}"
}

# ============================================================
# KMS-ключ для шифрования бакета
# ============================================================
resource "yandex_kms_symmetric_key" "bucket_key" {
  name              = "bucket-encryption-key"
  description       = "KMS key for Object Storage server-side encryption"
  default_algorithm = "AES_256"
  rotation_period   = "8760h"
}

# Права сервисного аккаунта на шифрование/дешифрование через KMS
resource "yandex_resourcemanager_folder_iam_member" "sa_kms_encrypter" {
  folder_id = var.folder_id
  role      = "kms.keys.encrypterDecrypter"
  member    = "serviceAccount:${yandex_iam_service_account.sa.id}"
}



resource "yandex_storage_bucket" "bucket" {
  access_key = yandex_iam_service_account_static_access_key.sa_key.access_key
  secret_key = yandex_iam_service_account_static_access_key.sa_key.secret_key
  bucket     = var.bucket_name
  force_destroy = true   

  anonymous_access_flags {
    read        = true
    list        = true
    config_read = true
  }

  # Шифрование содержимого бакета ключом KMS
  server_side_encryption_configuration {
    rule {
      apply_server_side_encryption_by_default {
        kms_master_key_id = yandex_kms_symmetric_key.bucket_key.id
        sse_algorithm     = "aws:kms"
      }
    }
  }

  # роли должны примениться до создания бакета
  depends_on = [
    yandex_resourcemanager_folder_iam_member.sa_storage_admin,
    yandex_resourcemanager_folder_iam_member.sa_editor,
    yandex_resourcemanager_folder_iam_member.sa_kms_encrypter,
  ]
}

resource "yandex_storage_object" "image" {
  access_key = yandex_iam_service_account_static_access_key.sa_key.access_key
  secret_key = yandex_iam_service_account_static_access_key.sa_key.secret_key
  bucket     = yandex_storage_bucket.bucket.id
  key        = "pic.jpg"
  source     = "pic.jpg"
  acl        = "public-read"
  depends_on = [yandex_storage_bucket.bucket]
}

# ============================================================
# Instance Group с LAMP
# ============================================================
resource "yandex_compute_instance_group" "lamp_ig" {
  name                = "lamp-ig"
  folder_id           = var.folder_id
  service_account_id  = yandex_iam_service_account.sa.id
  deletion_protection = false

  instance_template {
    platform_id = "standard-v3"

    resources {
      memory = 2
      cores  = 2
      core_fraction = 20
    }

    scheduling_policy {
    preemptible = true
  }

    boot_disk {
      mode = "READ_WRITE"
      initialize_params {
        image_id = "fd827b91d99psvq5fjit"
        size     = 10
      }
    }

    network_interface {
      network_id = yandex_vpc_network.network.id
      subnet_ids = [yandex_vpc_subnet.public.id]
      nat        = true
    }

    metadata = {
    user-data = <<-EOF
    #!/bin/bash
    cat > /var/www/html/index.html <<'HTML'
    <!DOCTYPE html>
    <html>
    <head>
      <meta charset="utf-8">
      <title>LAMP с картинкой из Object Storage</title>
    </head>
    <body>
      <h1>Виртуальная машина с LAMP</h1>
      <p>Картинка загружена из бакета:</p>
      <img src="https://${yandex_storage_bucket.bucket.bucket_domain_name}/${yandex_storage_object.image.key}" alt="S3 Image" width="500">
    </body>
    </html>
    HTML
  EOF
    }
  }

  scale_policy {
    fixed_scale {
      size = 3
    }
  }

  allocation_policy {
    zones = [var.zone]
  }

  deploy_policy {
    max_unavailable = 1
    max_creating    = 1
    max_expansion   = 1
    max_deleting    = 1
  }

  health_check {
    interval            = 30
    timeout             = 10
    healthy_threshold   = 2
    unhealthy_threshold = 2
    http_options {
      port = 80
      path = "/"
    }
  }

  load_balancer {
    target_group_name = "lamp-tg"
  }

  depends_on = [
    yandex_resourcemanager_folder_iam_member.sa_editor,
    yandex_iam_service_account_iam_member.sa_self_user,
  ]
}

# ============================================================
# Сетевой балансировщик
# ============================================================
resource "yandex_lb_network_load_balancer" "nlb" {
  name                = "lamp-nlb"
  deletion_protection = false

  listener {
    name = "http"
    port = 80
    external_address_spec {
      ip_version = "ipv4"
    }
  }

  attached_target_group {
    target_group_id = yandex_compute_instance_group.lamp_ig.load_balancer[0].target_group_id

    healthcheck {
      name                = "http"
      interval            = 2
      timeout             = 1
      unhealthy_threshold = 2
      healthy_threshold   = 5

      http_options {
        port = 80
        path = "/"
      }
    }
  }
}

# ============================================================
# Outputs
# ============================================================
output "nlb_external_ip" {
  description = "Публичный IP-адрес сетевого балансировщика"
  value       = one(one(yandex_lb_network_load_balancer.nlb.listener).external_address_spec).address
}

output "bucket_domain_name" {
  description = "Доменное имя бакета"
  value       = yandex_storage_bucket.bucket.bucket_domain_name
}

output "bucket_image_url" {
  description = "Прямая ссылка на картинку в бакете"
  value       = "https://${yandex_storage_bucket.bucket.bucket_domain_name}/${yandex_storage_object.image.key}"
}