variable "prefijo" {
  type        = string
  description = "Prefijo de nombres, p. ej. inv-local."
}

variable "source_dir" {
  type        = string
  description = "Directorio con el código de services/ingesta."
}

variable "bucket_landing_id" {
  type = string
}

variable "bucket_landing_arn" {
  type = string
}

variable "bucket_curado_id" {
  type = string
}

variable "bucket_curado_arn" {
  type = string
}

variable "tabla_control_nombre" {
  type = string
}

variable "tabla_control_arn" {
  type = string
}

variable "prefijos_validos" {
  type        = list(string)
  description = "Prefijos del landing que generan eventos. Deben coincidir con ESQUEMAS del handler."
  default     = ["ventas/intradia/", "inventario/intradia/", "catalogos/tiendas/", "catalogos/articulos/"]
}

variable "lambda_timeout" {
  type        = number
  description = "Segundos. El visibility timeout de la cola es 6x este valor."
  default     = 60
}

variable "batch_size" {
  type    = number
  default = 10
}

variable "max_receive_count" {
  type        = number
  description = "Intentos antes de mover el mensaje a la DLQ."
  default     = 5
}

variable "retencion_dlq_segundos" {
  type        = number
  description = "14 días: el máximo de SQS."
  default     = 1209600
}

variable "concurrencia_maxima" {
  type        = number
  description = "Máximo de Lambdas concurrentes que dispara la cola (mínimo 2)."
  default     = 5
}

variable "retencion_logs_dias" {
  type    = number
  default = 30
}

variable "tags" {
  type    = map(string)
  default = {}
}
