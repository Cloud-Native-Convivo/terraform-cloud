output "api_invoke_url" {
  description = "URL base de la API — el frontend (GitHub Pages) debe apuntar acá."
  value       = aws_apigatewayv2_stage.default.invoke_url
}

output "aws_account_id" {
  description = "ID de la cuenta AWS (Learner Lab) donde se desplegó la infraestructura."
  value       = data.aws_caller_identity.current.account_id
}

output "ecs_cluster_name" {
  description = "Nombre del cluster ECS de Convivo."
  value       = aws_ecs_cluster.main.name
}

output "cognito_user_pool_id" {
  description = "ID del User Pool de residentes."
  value       = aws_cognito_user_pool.residentes.id
}

output "cognito_app_client_id" {
  description = "Client ID público del frontend residente (VITE_COGNITO_CLIENT_ID)."
  value       = aws_cognito_user_pool_client.residentes.id
}

output "cognito_hosted_ui_domain" {
  description = "Dominio del Hosted UI de Cognito — el frontend residente redirige acá para login/signup con Google."
  value       = "${aws_cognito_user_pool_domain.residentes.domain}.auth.${var.aws_region}.amazoncognito.com"
}

output "kafka_ui_url" {
  description = "URL de la consola Kafka UI (solo lectura), sin barra final: la ruta /kafka-ui/{proxy+} de API Gateway exige algo tras la barra. Usuario convivo-admin; password en el secret convivo/kafka-ui/password de Secrets Manager."
  value       = "${trimsuffix(aws_apigatewayv2_stage.default.invoke_url, "/")}/kafka-ui"
}

output "rabbitmq_console_url" {
  description = "URL de la consola de management de RabbitMQ, sin barra final (la ruta /rabbitmq/{proxy+} de API Gateway exige algo tras la barra). Para ver colas usar el usuario convivo-observador (monitoring); password en el secret convivo/rabbitmq/observador de Secrets Manager."
  value       = "${trimsuffix(aws_apigatewayv2_stage.default.invoke_url, "/")}/rabbitmq"
}
