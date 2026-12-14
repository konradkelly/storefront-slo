output "instance_id" {
  value       = aws_instance.loadgen.id
  description = "For SSM: aws ssm start-session --target <id>"
}

output "public_ip" {
  value       = aws_eip.loadgen.public_ip
  description = "What the clusters' load balancers admit, next to your own IP"
}
