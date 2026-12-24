variable "cloud_id" {
  description = "ID облака в Yandex Cloud"
  type        = string
}

variable "folder_id" {
  description = "ID каталога в Yandex Cloud"
  type        = string
}

variable "zone" {
  description = "Зона доступности"
  type        = string
  default     = "ru-central1-a"
}

variable "student_name" {
  description = "Имя студента (используется в имени бакета)"
  type        = string
  default     = "Student_netology"
}

variable "token" {
  type        = string
  sensitive = true
}

variable "bucket_name" {
  description = "Статичное имя бакета)"
  type        = string
  default     = "www.scrlk.ru"
}