variable "prefijo" {
  type = string
}

variable "emails_alertas" {
  type        = list(string)
  description = "Correos suscritos al tópico de alertas (requieren confirmación)."
  default     = []
}

variable "cola_nombre" {
  type = string
}

variable "dlq_nombre" {
  type = string
}

variable "log_group_ingesta" {
  type = string
}

variable "lambdas" {
  type        = list(string)
  description = "Nombres de las Lambdas a vigilar (errores y throttles)."
}

variable "api_nombre" {
  type = string
}

variable "api_stage" {
  type = string
}

variable "tags" {
  type    = map(string)
  default = {}
}
