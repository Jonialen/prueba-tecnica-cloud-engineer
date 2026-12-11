variable "nombre" {
  type        = string
  description = "Nombre global del bucket."
}

variable "versionado" {
  type        = bool
  description = "Conserva versiones anteriores (reenvíos del origen, recuperación ante borrados)."
  default     = true
}

variable "dias_versiones_anteriores" {
  type    = number
  default = 90
}

variable "kms_key_arn" {
  type        = string
  description = "CMK para SSE-KMS. Si es null se usa SSE-S3 (AES256)."
  default     = null
}

variable "force_destroy" {
  type        = bool
  description = "Permite destruir el bucket con objetos dentro. Solo para entornos efímeros."
  default     = false
}

variable "tags" {
  type    = map(string)
  default = {}
}
