# Reemplaza Cloud Map (bloqueado en Learner Lab: LabRole sin permiso
# servicediscovery:CreatePrivateDnsNamespace). Único consumidor real era el
# integration_uri de API Gateway hacia bff — nada más resolvía *.convivo.local.
# NLB (no ALB): la subnet de microservicios vive en una sola AZ y ALB exige
# 2+ AZs distintas; NLB no tiene esa restricción.
resource "aws_lb" "internal" {
  name               = "${var.project}-nlb-internal"
  internal           = true
  load_balancer_type = "network"
  subnets            = [aws_subnet.microservices.id]
}

resource "aws_lb_target_group" "bff" {
  name        = "${var.project}-tg-bff"
  port        = 3000
  protocol    = "TCP"
  vpc_id      = aws_vpc.main.id
  target_type = "ip"

  health_check {
    protocol = "TCP"
    port     = "3000"
  }
}

resource "aws_lb_listener" "bff" {
  load_balancer_arn = aws_lb.internal.arn
  port              = 3000
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.bff.arn
  }
}

# Los microservicios de dominio también van por el NLB: es la única forma que
# tiene el BFF de resolverlos ahora que no hay Cloud Map (las IP de las tasks
# Fargate cambian en cada deploy). Un listener por puerto sobre el mismo NLB.
resource "aws_lb_target_group" "domain" {
  for_each           = var.domain_microservices
  name               = "${var.project}-tg-${each.key}"
  port               = each.value.port
  protocol           = "TCP"
  vpc_id             = aws_vpc.main.id
  target_type        = "ip"
  preserve_client_ip = false

  health_check {
    protocol = "TCP"
    port     = tostring(each.value.port)
  }
}

resource "aws_lb_listener" "domain" {
  for_each          = var.domain_microservices
  load_balancer_arn = aws_lb.internal.arn
  port              = each.value.port
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.domain[each.key].arn
  }
}

# RabbitMQ también se resuelve a través del NLB: Cloud Map no está disponible
# en Learner Lab (LabRole sin permiso de Service Discovery) y las IPs de Fargate son efímeras.
resource "aws_lb_target_group" "rabbitmq" {
  name               = "${var.project}-tg-rabbitmq"
  port               = 5672
  protocol           = "TCP"
  vpc_id             = aws_vpc.main.id
  target_type        = "ip"
  preserve_client_ip = false

  health_check {
    protocol = "TCP"
    port     = "5672"
  }
}

resource "aws_lb_listener" "rabbitmq" {
  load_balancer_arn = aws_lb.internal.arn
  port              = 5672
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.rabbitmq.arn
  }
}

# Consola de management de RabbitMQ (15672, servida bajo /rabbitmq). Listener propio
# porque API Gateway la integra por VPC Link contra ese listener, igual que kafka-ui.
resource "aws_lb_target_group" "rabbitmq_console" {
  name               = "${var.project}-tg-rabbitmq-console"
  port               = 15672
  protocol           = "TCP"
  vpc_id             = aws_vpc.main.id
  target_type        = "ip"
  preserve_client_ip = false

  health_check {
    protocol = "TCP"
    port     = "15672"
  }
}

resource "aws_lb_listener" "rabbitmq_console" {
  load_balancer_arn = aws_lb.internal.arn
  port              = 15672
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.rabbitmq_console.arn
  }
}

# Mailpit (correo de prueba, SES no disponible en Academy Learner Lab). SMTP
# (1025) es el puerto funcional -- lo usa ms-espacios-comunes para enviar
# correo, mismo motivo que RabbitMQ 5672 arriba (Cloud Map bloqueado, IPs de
# Fargate efimeras). La bandeja web (8025) es acceso humano a los correos
# capturados.
resource "aws_lb_target_group" "mailpit_smtp" {
  name               = "${var.project}-tg-mailpit-smtp"
  port               = 1025
  protocol           = "TCP"
  vpc_id             = aws_vpc.main.id
  target_type        = "ip"
  preserve_client_ip = false

  health_check {
    protocol = "TCP"
    port     = "1025"
  }
}

resource "aws_lb_listener" "mailpit_smtp" {
  load_balancer_arn = aws_lb.internal.arn
  port              = 1025
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.mailpit_smtp.arn
  }
}

resource "aws_lb_target_group" "mailpit" {
  name               = "${var.project}-tg-mailpit"
  port               = 8025
  protocol           = "TCP"
  vpc_id             = aws_vpc.main.id
  target_type        = "ip"
  preserve_client_ip = false

  health_check {
    protocol = "TCP"
    port     = "8025"
  }
}

resource "aws_lb_listener" "mailpit" {
  load_balancer_arn = aws_lb.internal.arn
  port              = 8025
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.mailpit.arn
  }
}

# Kafka (broker unico KRaft) y su consola web (kafka-ui). Mismo motivo que
# RabbitMQ: Cloud Map bloqueado en Learner Lab e IPs de Fargate efimeras. El
# 9092 del NLB es la direccion que el broker anuncia (advertised.listeners),
# asi que cualquier cliente de la VPC, incluidos ms-espacios-comunes y
# ms-condominios, llega al broker por aca. kafka-ui (8080) tiene su propio
# listener porque API Gateway la integra por VPC Link contra ese listener.
resource "aws_lb_target_group" "kafka" {
  name               = "${var.project}-tg-kafka"
  port               = 9092
  protocol           = "TCP"
  vpc_id             = aws_vpc.main.id
  target_type        = "ip"
  preserve_client_ip = false

  health_check {
    protocol = "TCP"
    port     = "9092"
  }
}

resource "aws_lb_listener" "kafka" {
  load_balancer_arn = aws_lb.internal.arn
  port              = 9092
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.kafka.arn
  }
}

resource "aws_lb_target_group" "kafka_ui" {
  name               = "${var.project}-tg-kafka-ui"
  port               = 8080
  protocol           = "TCP"
  vpc_id             = aws_vpc.main.id
  target_type        = "ip"
  preserve_client_ip = false

  health_check {
    protocol = "TCP"
    port     = "8080"
  }
}

resource "aws_lb_listener" "kafka_ui" {
  load_balancer_arn = aws_lb.internal.arn
  port              = 8080
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.kafka_ui.arn
  }
}
