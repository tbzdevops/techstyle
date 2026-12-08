provider "aws" {
  region = var.aws_region
}

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "aws_vpc" "k8s_vpc" {
  cidr_block           = var.vpc_cidr
  enable_dns_hostnames = true
  enable_dns_support   = true

  tags = {
    Name    = "${var.project_name}-vpc"
    Project = var.project_name
  }
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.k8s_vpc.id

  tags = {
    Name    = "${var.project_name}-igw"
    Project = var.project_name
  }
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.k8s_vpc.id
  cidr_block              = var.subnet_cidr
  map_public_ip_on_launch = true

  tags = {
    Name    = "${var.project_name}-subnet"
    Project = var.project_name
  }
}

resource "aws_route_table" "public_rt" {
  vpc_id = aws_vpc.k8s_vpc.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }

  tags = {
    Name    = "${var.project_name}-rt"
    Project = var.project_name
  }
}

resource "aws_route_table_association" "public_assoc" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public_rt.id
}

resource "aws_security_group" "k8s_sg" {
  name        = "${var.project_name}-sg"
  description = "Security Group fuer den TechStyle MicroK8s Cluster"
  vpc_id      = aws_vpc.k8s_vpc.id

  ingress {
    description = "SSH"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.admin_cidr]
  }

  ingress {
    description = "Kubernetes API (MicroK8s)"
    from_port   = 16443
    to_port     = 16443
    protocol    = "tcp"
    cidr_blocks = [var.admin_cidr]
  }

  ingress {
    description = "HTTP Ingress"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTPS Ingress"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "NodePort Services"
    from_port   = 30000
    to_port     = 32767
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # Cluster-interner Verkehr (MicroK8s Cluster-Agent 25000, dqlite 19001,
  # Kubelet 10250, Calico VXLAN 4789/udp) – Quelle ist die Gruppe selbst.
  ingress {
    description = "Cluster intern"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    self        = true
  }

  egress {
    description = "All outbound"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name    = "${var.project_name}-sg"
    Project = var.project_name
  }
}

resource "aws_key_pair" "k8s_key" {
  count      = var.ssh_public_key != "" ? 1 : 0
  key_name   = "${var.project_name}-key"
  public_key = var.ssh_public_key
}

# Join-Token wird vorab erzeugt: Der Master registriert ihn mit
# "microk8s add-node --token", die Worker treten damit bei.
# So kommt der Cluster ohne SSH oder Ansible aus, alles läuft in cloud-init.
resource "random_password" "join_token" {
  length  = 32
  special = false
}

locals {
  key_name = var.ssh_public_key != "" ? aws_key_pair.k8s_key[0].key_name : null

  # Die Argo-CD-Root-Application liegt im Repo; Terraform bettet sie nur ein.
  root_app = file("${path.module}/../argocd/root-app.yaml")
}

resource "aws_instance" "master" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.instance_type_master
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.k8s_sg.id]
  key_name               = local.key_name

  root_block_device {
    volume_size = var.root_volume_size
    volume_type = "gp3"
  }

  user_data = templatefile("${path.module}/cloud-init/master.yaml.tftpl", {
    microk8s_channel = var.microk8s_channel
    join_token       = random_password.join_token.result
    join_token_ttl   = var.join_token_ttl
    root_app         = local.root_app
    ghcr_username    = var.ghcr_username
    ghcr_pull_token  = var.ghcr_pull_token
  })

  # cloud-init läuft nur beim ersten Boot. Spätere Änderungen am Template
  # oder an der Root-App sollen den Cluster nicht neu aufsetzen: Ab dem
  # Bootstrap ist Git (Argo CD) die Quelle der Wahrheit.
  lifecycle {
    ignore_changes = [ami, user_data]
  }

  tags = {
    Name    = "${var.project_name}-master"
    Role    = "master"
    Project = var.project_name
  }
}

resource "aws_instance" "worker" {
  count                  = var.worker_count
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.instance_type_worker
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.k8s_sg.id]
  key_name               = local.key_name

  root_block_device {
    volume_size = var.root_volume_size
    volume_type = "gp3"
  }

  user_data = templatefile("${path.module}/cloud-init/worker.yaml.tftpl", {
    microk8s_channel = var.microk8s_channel
    join_token       = random_password.join_token.result
    master_ip        = aws_instance.master.private_ip
  })

  lifecycle {
    ignore_changes = [ami, user_data]
  }

  tags = {
    Name    = "${var.project_name}-worker-${count.index + 1}"
    Role    = "worker"
    Project = var.project_name
  }
}
