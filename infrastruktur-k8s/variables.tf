variable "aws_region" {
  description = "AWS Region"
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Projektname, wird für Namen und Tags verwendet"
  type        = string
  default     = "techstyle-k8s"
}

variable "vpc_cidr" {
  description = "CIDR für das VPC"
  type        = string
  default     = "10.0.0.0/16"
}

variable "subnet_cidr" {
  description = "CIDR für das Subnet"
  type        = string
  default     = "10.0.1.0/24"
}

variable "instance_type_master" {
  description = "EC2 Instanztyp für den Master (Argo CD braucht mindestens 4 GB RAM)"
  type        = string
  default     = "t3.medium"
}

variable "instance_type_worker" {
  description = "EC2 Instanztyp für die Worker"
  type        = string
  default     = "t3.medium"
}

variable "worker_count" {
  description = "Anzahl Worker Nodes"
  type        = number
  default     = 2
}

variable "root_volume_size" {
  description = "Grösse der Root-Disk pro Node in GiB"
  type        = number
  default     = 20
}

variable "microk8s_channel" {
  description = "Snap-Channel für MicroK8s (gleiche Version auf allen Nodes)"
  type        = string
  default     = "1.32/stable"
}

variable "join_token_ttl" {
  description = "Gültigkeit des Join-Tokens in Sekunden. Die Worker müssen innerhalb dieser Zeit beitreten."
  type        = number
  default     = 7200
}

variable "ssh_public_key" {
  description = "SSH Public Key für den Zugriff auf die Nodes (leer = kein Key Pair)"
  type        = string
  default     = ""
}

variable "ghcr_username" {
  description = "GitHub-Benutzer, dem der GHCR-Token gehört"
  type        = string
  default     = ""
}

variable "ghcr_pull_token" {
  description = "Classic PAT mit read:packages für das private GHCR-Package (leer = öffentliches Package)"
  type        = string
  default     = ""
  sensitive   = true
}

variable "admin_cidr" {
  description = "Netz, aus dem SSH und die Kubernetes-API erreichbar sind"
  type        = string
  default     = "0.0.0.0/0"
}
