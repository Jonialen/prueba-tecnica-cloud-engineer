variable "prefijo" {
  type = string
}

variable "source_dir" {
  type        = string
  description = "Directorio con el código de services/api_archivos."
}

variable "tabla_control_nombre" {
  type = string
}

variable "tabla_control_arn" {
  type = string
}

variable "stage" {
  type    = string
  default = "v1"
}

variable "autorizacion" {
  type        = string
  description = "NONE en local. En prod: AWS_IAM (o un authorizer), ver docs/ARQUITECTURA.md."
  default     = "NONE"
}

variable "throttling_rps" {
  type    = number
  default = 10
}

variable "retencion_logs_dias" {
  type    = number
  default = 30
}

variable "tags" {
  type    = map(string)
  default = {}
}
