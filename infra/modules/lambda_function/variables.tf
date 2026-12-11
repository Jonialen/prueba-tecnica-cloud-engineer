variable "nombre" {
  type = string
}

variable "source_dir" {
  type        = string
  description = "Directorio con el código de la Lambda (se empaqueta en zip)."
}

variable "handler" {
  type    = string
  default = "handler.handler"
}

variable "runtime" {
  type    = string
  default = "python3.12"
}

variable "timeout" {
  type    = number
  default = 30
}

variable "memoria_mb" {
  type    = number
  default = 256
}

variable "variables_entorno" {
  type    = map(string)
  default = {}
}

variable "politica_json" {
  type        = string
  description = "Permisos adicionales (JSON) además de escribir sus logs. null = ninguno."
  default     = null
}

variable "tags" {
  type    = map(string)
  default = {}
}

variable "retencion_logs_dias" {
  type    = number
  default = 30
}

variable "kms_key_arn" {
  type        = string
  description = "CMK para cifrar el log group. null = cifrado por defecto de CloudWatch."
  default     = null
}
