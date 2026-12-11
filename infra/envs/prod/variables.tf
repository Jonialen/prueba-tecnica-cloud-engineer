variable "region" {
  type    = string
  default = "us-east-1"
}

variable "entorno" {
  type    = string
  default = "prod"
}

variable "db_usuario" {
  type = string
}

variable "db_clase" {
  type    = string
  default = "db.t4g.medium"
}

variable "db_multi_az" {
  type        = bool
  description = "Standby síncrono en otra AZ. Ver docs/ARQUITECTURA.md (RTO)."
  default     = true
}

variable "db_snapshot_cifrado" {
  type        = string
  description = "Snapshot cifrado desde el que se restaura la base al migrar. null = base nueva."
  default     = null
}
