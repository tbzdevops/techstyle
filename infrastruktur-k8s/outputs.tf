output "master_public_ip" {
  description = "Öffentliche IP des Masters"
  value       = aws_instance.master.public_ip
}

output "worker_public_ips" {
  description = "Öffentliche IPs der Worker"
  value       = aws_instance.worker[*].public_ip
}

output "app_url" {
  description = "TechStyle über den Ingress (jede Node-IP funktioniert)"
  value       = "http://${aws_instance.master.public_ip}/"
}

output "kubernetes_api_endpoint" {
  description = "Kubernetes API (MicroK8s)"
  value       = "https://${aws_instance.master.public_ip}:16443"
}

output "argocd_ui" {
  description = "Argo CD UI per SSH-Tunnel öffnen, danach https://localhost:8080"
  value       = "ssh -L 8080:localhost:8080 ubuntu@${aws_instance.master.public_ip} 'microk8s kubectl -n argocd port-forward $(microk8s kubectl -n argocd get svc -l app.kubernetes.io/component=server -o name) 8080:443'"
}
