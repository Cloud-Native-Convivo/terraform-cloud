locals {
  entra_issuer = "https://login.microsoftonline.com/${var.entra_tenant_id}/v2.0"
  entra_jwks   = "https://login.microsoftonline.com/${var.entra_tenant_id}/discovery/v2.0/keys"

  # El frontend desplegado emite tokens con un User Pool de otra cuenta del Learner Lab. Si se
  # definen las variables cognito_external_*, el bff y los microservicios validan contra ese pool
  # (su JWKS es publico, no requiere permisos entre cuentas); si no, usan el pool de esta cuenta.
  cognito_pool_id   = var.cognito_external_user_pool_id != "" ? var.cognito_external_user_pool_id : aws_cognito_user_pool.residentes.id
  cognito_client_id = var.cognito_external_client_id != "" ? var.cognito_external_client_id : aws_cognito_user_pool_client.residentes.id

  cognito_issuer = "https://cognito-idp.${var.aws_region}.amazonaws.com/${local.cognito_pool_id}"
  cognito_jwks   = "${local.cognito_issuer}/.well-known/jwks.json"

  # Env comunes a todo microservicio de dominio + bff: permiten revalidar el JWT de CUALQUIERA
  # de los dos issuers a nivel de servicio (defensa en profundidad, RF-T.4), sin secreto
  # compartido — cada servicio decide según el issuer del token cuál JWKS usar.
  entra_env = [
    { name = "ENTRA_TENANT_ID", value = var.entra_tenant_id },
    { name = "ENTRA_AUDIENCE", value = var.entra_audience },
    { name = "ENTRA_API_CLIENT_ID", value = var.entra_audience },
    { name = "ENTRA_ISSUER", value = local.entra_issuer },
    { name = "ENTRA_JWKS_URI", value = local.entra_jwks },
  ]

  cognito_env = [
    { name = "COGNITO_USER_POOL_ID", value = local.cognito_pool_id },
    { name = "COGNITO_APP_CLIENT_ID", value = local.cognito_client_id },
    { name = "COGNITO_ISSUER", value = local.cognito_issuer },
    { name = "COGNITO_JWKS_URI", value = local.cognito_jwks },
  ]

  identity_env = concat(local.entra_env, local.cognito_env)

  # Única PDB que sirve la imagen gvenzl/oracle-free. Vale para los dos
  # microservicios: cada uno corre su propia instancia como sidecar.
  oracle_pdb = "FREEPDB1"

  # Oracle sidecar config por microservicio de dominio
  oracle_env = {
    "ms-espacios-comunes" = {
      db_name = "espacios_db"
      db_user = "espacios_user"
    }
    "ms-gastos-comunes" = {
      db_name = "gastos_db"
      db_user = "gastos_user"
    }
    "ms-condominios" = {
      db_name = "condominios_db"
      db_user = "condominios_user"
    }
  }
}

# ponytail: healthCheck asume un endpoint HTTP GET /health en cada contenedor (framework-agnostic).

resource "aws_ecs_task_definition" "config_server" {
  family                   = "${var.project}-config-server"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = data.aws_iam_role.lab.arn
  task_role_arn            = data.aws_iam_role.lab.arn

  volume {
    name = "config-keystore"
    efs_volume_configuration {
      file_system_id     = aws_efs_file_system.config_server_keystore.id
      root_directory     = "/"
      transit_encryption = "ENABLED"
      authorization_config {
        access_point_id = aws_efs_access_point.config_server_keystore.id
        iam             = "DISABLED"
      }
    }
  }

  container_definitions = jsonencode([
    {
      # application.yml exige server.ssl.enabled = true y un keystore PKCS12
      # en SSL_KEYSTORE_PATH (sin default: "nunca activar sin TLS en AWS").
      # Reusa la misma imagen del config-server (ya tiene keytool via su JRE
      # base) solo para generar el keystore self-signed una vez en el volumen
      # EFS compartido -- mismo patron que rabbitmq-init/rabbitmq-bootstrap.
      name  = "config-server-tls-init"
      image = "docker.io/${var.docker_hub_user}/config-server-cloud:latest"
      repositoryCredentials = {
        credentialsParameter = aws_secretsmanager_secret.dockerhub.arn
      }
      essential  = false
      entryPoint = ["sh", "-c"]
      # replace(...,"\r","") -- el archivo .tf tiene CRLF (Windows); sin esto,
      # el heredoc deja \r embebidos en el string y ash lo lee como
      # "set -e\r" -> "illegal option -" (nunca llega a ejecutar el script).
      command = [
        replace(<<-EOT
        set -e
        if [ ! -f /run/secrets/keystore.p12 ]; then
          keytool -genkeypair -alias config-server -keyalg RSA -keysize 2048 -validity 3650 \
            -keystore /run/secrets/keystore.p12 -storetype PKCS12 \
            -storepass "$SSL_KEYSTORE_PASSWORD" -keypass "$SSL_KEYSTORE_PASSWORD" \
            -dname "CN=convivo-config-server,OU=Convivo,O=Convivo,L=Santiago,ST=RM,C=CL"
        fi
        EOT
        , "\r", "")
      ]
      secrets = [
        { name = "SSL_KEYSTORE_PASSWORD", valueFrom = aws_secretsmanager_secret.ssl_keystore.arn },
      ]
      mountPoints = [
        { sourceVolume = "config-keystore", containerPath = "/run/secrets" },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service["config-server"].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "tls-init"
        }
      }
    },
    {
      name  = "config-server"
      image = "docker.io/${var.docker_hub_user}/config-server-cloud:latest"
      repositoryCredentials = {
        credentialsParameter = aws_secretsmanager_secret.dockerhub.arn
      }
      dependsOn = [
        { containerName = "config-server-tls-init", condition = "SUCCESS" },
      ]
      portMappings = [{ containerPort = 8888, protocol = "tcp" }]
      environment = [
        { name = "CONFIG_SERVER_USER", value = "admin" },
        { name = "SSL_KEYSTORE_PATH", value = "file:/run/secrets/keystore.p12" },
      ]
      secrets = [
        { name = "CONFIG_SERVER_PASSWORD", valueFrom = aws_secretsmanager_secret.config_server.arn },
        { name = "SSL_KEYSTORE_PASSWORD", valueFrom = aws_secretsmanager_secret.ssl_keystore.arn },
      ]
      mountPoints = [
        { sourceVolume = "config-keystore", containerPath = "/run/secrets" },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service["config-server"].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "ecs"
        }
      }
      healthCheck = {
        # -k: certificado self-signed, igual que el HEALTHCHECK del propio
        # Dockerfile de config-server-cloud ("curl -fsk https://...").
        command     = ["CMD-SHELL", "curl -kf https://localhost:8888/actuator/health || exit 1"]
        interval    = 30
        timeout     = 10
        retries     = 3
        startPeriod = 120
      }
    }
  ])
}

resource "aws_ecs_task_definition" "discovery_server" {
  family                   = "${var.project}-discovery-server"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = data.aws_iam_role.lab.arn
  task_role_arn            = data.aws_iam_role.lab.arn

  # Mismo keystore TLS que genera el sidecar config-server-tls-init: el access point fuerza
  # uid 100 para cualquier cliente, asi que discovery lo lee sin sidecar propio. Si arranca
  # antes que config-server en un ambiente nuevo, el keystore aun no existe y ECS reinicia
  # la task hasta que aparezca.
  volume {
    name = "config-keystore"
    efs_volume_configuration {
      file_system_id     = aws_efs_file_system.config_server_keystore.id
      root_directory     = "/"
      transit_encryption = "ENABLED"
      authorization_config {
        access_point_id = aws_efs_access_point.config_server_keystore.id
        iam             = "DISABLED"
      }
    }
  }

  container_definitions = jsonencode([
    {
      name  = "discovery-server"
      image = "docker.io/${var.docker_hub_user}/discovery-server-cloud:latest"
      repositoryCredentials = {
        credentialsParameter = aws_secretsmanager_secret.dockerhub.arn
      }
      portMappings = [{ containerPort = 8761, protocol = "tcp" }]
      environment = [
        # application.yml exige server.ssl.enabled = true (SSL_KEYSTORE_PATH sin default) y
        # logback-spring.xml solo define appender para dev|test|default|local y prod: con
        # el perfil "aws" solo la app no escribia ningun log y su fallo era invisible.
        { name = "SPRING_PROFILES_ACTIVE", value = "aws,prod" },
        { name = "SPRING_CONFIG_IMPORT", value = "optional:configserver:https://${aws_lb.internal.dns_name}:8888" },
        { name = "DISCOVERY_USER", value = "admin" },
        { name = "SSL_KEYSTORE_PATH", value = "file:/run/secrets/keystore.p12" },
      ]
      secrets = [
        { name = "DISCOVERY_PASSWORD", valueFrom = aws_secretsmanager_secret.discovery.arn },
        { name = "SPRING_SECURITY_USER_PASSWORD", valueFrom = aws_secretsmanager_secret.discovery.arn },
        { name = "SSL_KEYSTORE_PASSWORD", valueFrom = aws_secretsmanager_secret.ssl_keystore.arn },
      ]
      mountPoints = [
        { sourceVolume = "config-keystore", containerPath = "/run/secrets", readOnly = true },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service["discovery-server"].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "ecs"
        }
      }
      healthCheck = {
        # -k: certificado self-signed del keystore compartido, igual que config-server.
        command     = ["CMD-SHELL", "curl -kf https://localhost:8761/actuator/health || exit 1"]
        interval    = 30
        timeout     = 10
        retries     = 3
        startPeriod = 120
      }
    }
  ])
}
# config-server y discovery-server son Java/Spring Boot fijo (sin equivalente
# servidor en otro lenguaje del stack), por eso su healthCheck usa /actuator/health directo.
# TD-12 cerrado: separados también en la infraestructura real, ya no unificados.

resource "aws_ecs_task_definition" "rabbitmq" {
  family                   = "${var.project}-rabbitmq"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = data.aws_iam_role.lab.arn
  task_role_arn            = data.aws_iam_role.lab.arn

  # Volumen persistente EFS (aws_efs_file_system.rabbitmq) montado en /var/lib/rabbitmq:
  # el overlay filesystem por defecto de Fargate da eacces al intentar
  # leer/escribir .erlang.cookie ahí (bug conocido de la imagen oficial en
  # Fargate); un volumen propio EFS evita ese overlay y asegura persistencia.
  volume {
    name = "rabbitmq-data"
    efs_volume_configuration {
      file_system_id     = aws_efs_file_system.rabbitmq.id
      root_directory     = "/"
      transit_encryption = "ENABLED"
    }
  }

  container_definitions = jsonencode([
    {
      # Init container: corre como root SOLO para dejar el volumen compartido
      # con permisos de rabbitmq (uid 999) antes de que arranque el server.
      # Antes se intento user=0 en el contenedor de rabbitmq confiando en que
      # el propio docker-entrypoint.sh hiciera el chown+gosu, pero ese chown
      # no persiste en el overlay de Fargate -> el volumen EFS soluciona permisos.
      name       = "rabbitmq-init"
      image      = "docker.io/library/busybox:1"
      essential  = false
      user       = "0"
      entryPoint = ["sh", "-c"]
      command    = ["mkdir -p /var/lib/rabbitmq && chown -R 999:999 /var/lib/rabbitmq && chmod 700 /var/lib/rabbitmq"]
      mountPoints = [
        { sourceVolume = "rabbitmq-data", containerPath = "/var/lib/rabbitmq" },
      ]
    },
    {
      name  = "rabbitmq"
      image = "docker.io/library/rabbitmq:4-management"
      user  = "999:999" # uid rabbitmq directo: sin gosu interno, docker-entrypoint.sh salta el privilege-drop que fallaba
      dependsOn = [
        { containerName = "rabbitmq-init", condition = "SUCCESS" },
      ]
      repositoryCredentials = {
        credentialsParameter = aws_secretsmanager_secret.dockerhub.arn
      }
      mountPoints = [
        { sourceVolume = "rabbitmq-data", containerPath = "/var/lib/rabbitmq" },
      ]
      portMappings = [
        { containerPort = 5672, protocol = "tcp" },
        { containerPort = 15672, protocol = "tcp" },
      ]
      environment = [
        # sin esto, el entrypoint falla con "Error when reading
        # /var/lib/rabbitmq/.erlang.cookie: eacces" en el filesystem efímero
        # de Fargate al intentar autogenerarlo (bug conocido de la imagen
        # oficial en Fargate). Nodo único, sin clustering: no es secreto real.
        { name = "RABBITMQ_ERLANG_COOKIE", value = "convivo-rabbitmq-cookie" },
        # API Gateway cuelga la consola de management en /rabbitmq sin reescribir el
        # path (como kafka-ui), asi que RabbitMQ la sirve bajo ese prefijo: la UI y la
        # API quedan en /rabbitmq/... y el bootstrap llama a /rabbitmq/api. Equivale a
        # management.path_prefix = /rabbitmq; en env va como arg Erlang porque la
        # imagen no trae conf.d que escribir. Probado con rabbitmq:4-management.
        { name = "RABBITMQ_SERVER_ADDITIONAL_ERL_ARGS", value = "-rabbitmq_management path_prefix \"/rabbitmq\"" },
        # Sin usuario propio, el broker corre con el "guest" default, que
        # RabbitMQ restringe a conexiones desde localhost. Este admin solo lo
        # usan rabbitmq-bootstrap y la UI de management: los servicios entran
        # con su propio usuario de permisos mínimos (secrets.tf).
        { name = "RABBITMQ_DEFAULT_USER", value = local.rabbitmq_admin_user },
      ]
      secrets = [
        { name = "RABBITMQ_DEFAULT_PASS", valueFrom = aws_secretsmanager_secret.rabbitmq["admin"].arn },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service["rabbitmq"].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "ecs"
        }
      }
      healthCheck = {
        command     = ["CMD-SHELL", "rabbitmq-diagnostics -q ping || exit 1"]
        interval    = 30
        timeout     = 10
        retries     = 3
        startPeriod = 60
      }
    },
    {
      # Crea los usuarios por servicio vía API de management en cada arranque:
      # las PUT son idempotentes, así que sobre el volumen EFS persistente solo
      # reafirma usuarios y permisos (y repone las passwords si se rotaron).
      # Mientras corre, los servicios reciben ACCESS_REFUSED y reintentan la conexión.
      name       = "rabbitmq-bootstrap"
      image      = "docker.io/curlimages/curl:8.11.1"
      essential  = false
      entryPoint = ["sh", "-c"]
      command    = [local.rabbitmq_bootstrap_script]
      dependsOn = [
        { containerName = "rabbitmq", condition = "HEALTHY" },
      ]
      repositoryCredentials = {
        credentialsParameter = aws_secretsmanager_secret.dockerhub.arn
      }
      environment = [
        { name = "RABBITMQ_DEFAULT_USER", value = local.rabbitmq_admin_user },
      ]
      secrets = concat(
        [{ name = "RABBITMQ_DEFAULT_PASS", valueFrom = aws_secretsmanager_secret.rabbitmq["admin"].arn }],
        [{ name = "RABBITMQ_PASS_OBSERVADOR", valueFrom = aws_secretsmanager_secret.rabbitmq["observador"].arn }],
        [for nombre, u in local.rabbitmq_usuarios : { name = u.env, valueFrom = aws_secretsmanager_secret.rabbitmq[nombre].arn }],
      )
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service["rabbitmq"].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "bootstrap"
        }
      }
    }
  ])
}

resource "aws_ecs_task_definition" "mailpit" {
  family                   = "${var.project}-mailpit"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = data.aws_iam_role.lab.arn
  task_role_arn            = data.aws_iam_role.lab.arn

  container_definitions = jsonencode([
    {
      name  = "mailpit"
      image = "docker.io/axllent/mailpit:latest"
      repositoryCredentials = {
        credentialsParameter = aws_secretsmanager_secret.dockerhub.arn
      }
      portMappings = [
        { containerPort = 1025, protocol = "tcp" },
        { containerPort = 8025, protocol = "tcp" },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service["mailpit"].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "ecs"
        }
      }
      healthCheck = {
        command     = ["CMD-SHELL", "wget -q --spider http://localhost:8025/api/v1/info || exit 1"]
        interval    = 30
        timeout     = 10
        retries     = 3
        startPeriod = 30
      }
    }
  ])
}
# Mailpit: SMTP de prueba para la demo en AWS (SES no disponible en Academy
# Learner Lab). Sin volumen persistente: los correos capturados se pierden
# si el task se reinicia -- aceptable para una demo, no para produccion real.

# Script del sidecar rabbitmq-bootstrap. Las passwords llegan como variables de
# entorno desde Secrets Manager ($RABBITMQ_PASS_*): nunca quedan en la task
# definition ni en el state en texto plano.
locals {
  # replace(...,"\r","") -- el archivo .tf tiene CRLF (Windows); sin esto,
  # el heredoc deja \r embebidos en el string y ash lo lee como "set -eu\r"
  # -> "illegal option -" (el sidecar nunca llega a crear los usuarios, y
  # bff queda en loop de "PLAIN login refused" contra RabbitMQ).
  rabbitmq_bootstrap_script = replace(<<-EOT
    set -eu
    api() { curl -fsS --retry 20 --retry-connrefused --retry-delay 3 -u "$RABBITMQ_DEFAULT_USER:$RABBITMQ_DEFAULT_PASS" -X PUT -H 'content-type: application/json' "http://localhost:15672/rabbitmq/api/$1" -d "$2"; }
    # Sin esto, las topic-permissions de abajo dan 400 "no_such_exchange":
    # el exchange lo declara el BFF (messaging.service.ts, assertExchange)
    # recien al conectarse, pero no puede conectarse sin permisos, y los
    # permisos de topic no se pueden setear sobre un exchange que no existe
    # todavia -- dependencia circular. Se declara aca, idempotente, con el
    # mismo tipo/durable que usa el BFF.
    api 'exchanges/%2F/espacios_events' '{"type":"topic","durable":true}'
    %{~for nombre, u in local.rabbitmq_usuarios}
    api 'users/${nombre}' '{"password":"'"${"$"}${u.env}"'","tags":""}'
    api 'permissions/%2F/${nombre}' '{"configure":"${u.recursos}","write":"${u.recursos}","read":"${u.recursos}"}'
    api 'topic-permissions/%2F/${nombre}' '{"exchange":"espacios_events","write":"${u.topic_write}","read":".*"}'
    %{~endfor}
    # Usuario de la consola web compartida: monitoring ve colas; permisos vacios = no lee mensajes ni purga.
    api 'users/${local.rabbitmq_observador_user}' '{"password":"'"$RABBITMQ_PASS_OBSERVADOR"'","tags":"monitoring"}'
    api 'permissions/%2F/${local.rabbitmq_observador_user}' '{"configure":"","write":"","read":""}'
    echo "rabbitmq-bootstrap: usuarios por servicio creados"
  EOT
  , "\r", "")
}
# TD-11 resuelto: RabbitMQ self-hosted en Fargate con volumen persistente EFS (aws_efs_file_system.rabbitmq).
# Imagen oficial de Docker Hub, no requiere build propio.

resource "aws_ecs_task_definition" "bff" {
  family                   = "${var.project}-bff"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "512"
  memory                   = "1024"
  execution_role_arn       = data.aws_iam_role.lab.arn
  task_role_arn            = data.aws_iam_role.lab.arn

  container_definitions = jsonencode([
    {
      name  = "bff"
      image = "docker.io/${var.docker_hub_user}/bff-convivo:latest" # todos los servicios usan :latest, publicado desde main por el workflow docker de cada repo
      repositoryCredentials = {
        credentialsParameter = aws_secretsmanager_secret.dockerhub.arn
      }
      portMappings = [{ containerPort = 3000, protocol = "tcp" }]
      environment = concat(local.identity_env, [
        { name = "PORT", value = "3000" },
        { name = "NODE_ENV", value = "production" },
        { name = "COGNITO_REGION", value = var.aws_region },
        # Sin estos el BFF cae a su default localhost:808x y el reverse proxy
        # no llega a ningún lado. El BFF les agrega el path (/api/v1/... para
        # espacios), así que acá va solo la base.
        { name = "ESPACIOS_COMUNES_URL", value = "http://${aws_lb.internal.dns_name}:${var.domain_microservices["ms-espacios-comunes"].port}" },
        { name = "GASTOS_COMUNES_URL", value = "http://${aws_lb.internal.dns_name}:${var.domain_microservices["ms-gastos-comunes"].port}" },
        { name = "CONDOMINIOS_URL", value = "http://${aws_lb.internal.dns_name}:${var.domain_microservices["ms-condominios"].port}" },
        # Default del BFF son 2s: arranque en frío de JVM/Oracle lo supera y
        # abre el circuit breaker antes de que el downstream llegue a responder.
        { name = "PROXY_TIMEOUT_MS", value = "10000" },
        # RabbitMQ Queue-based Load Leveler
        { name = "RABBITMQ_ENABLED", value = "true" },
        { name = "RABBITMQ_EXCHANGE", value = "espacios_events" },
        { name = "EUREKA_USER", value = "admin" },
        { name = "EUREKA_HOST", value = "${aws_lb.internal.dns_name}:8761" },
      ])
      secrets = [
        { name = "EUREKA_PASSWORD", valueFrom = aws_secretsmanager_secret.discovery.arn },
        # URL amqp:// con usuario "bff" y su password embebidos (secrets.tf)
        { name = "RABBITMQ_URLS", valueFrom = aws_secretsmanager_secret.rabbitmq_bff_url.arn },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service["bff"].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "ecs"
        }
      }
      healthCheck = {
        command     = ["CMD-SHELL", "wget -q --spider http://localhost:3000/api/health || curl -f http://localhost:3000/api/health || exit 1"]
        interval    = 30
        timeout     = 10
        retries     = 3
        startPeriod = 90
      }
    }
  ])
}
# BFF en NestJS 12 / TypeScript (puerto 3000, health en /health). CPU/memory subidos para Node.js.

# La imagen gvenzl/oracle-free:*-faststart trae la base ya creada (control files
# y datafiles) en /opt/oracle/oradata/FREE. Un volumen EFS vacio montado sobre
# esa ruta oculta esos archivos y el primer arranque falla en ~10 s con
# ORA-00205. Docker copia el contenido de la imagen al volumen la primera vez,
# EFS no. Este contenedor monta el EFS en otra ruta y copia la base una sola vez:
# si ya existe el control file no hace nada, asi que los datos persisten entre
# reinicios. Si no existe, borra el dbconfig que dejo un arranque fallido y copia.
# Una sola linea a proposito: sin heredoc no hay riesgo de CRLF en el script.
locals {
  oracle_seed_containers = {
    for nombre, _ in var.domain_microservices : nombre => {
      name                  = "oracle-seed"
      image                 = "docker.io/gvenzl/oracle-free:23-slim-faststart"
      essential             = false
      user                  = "54321"
      entryPoint            = ["sh", "-c"]
      command               = ["[ -f /mnt/oradata/FREE/control01.ctl ] || { rm -rf /mnt/oradata/dbconfig /mnt/oradata/FREE && cp -a --no-preserve=ownership /opt/oracle/oradata/. /mnt/oradata/; }"]
      repositoryCredentials = { credentialsParameter = aws_secretsmanager_secret.dockerhub.arn }
      mountPoints           = [{ sourceVolume = "oracle-data", containerPath = "/mnt/oradata" }]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service["oracle-${nombre}"].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "seed"
        }
      }
    }
  }
}

resource "aws_ecs_task_definition" "domain" {
  for_each                 = var.domain_microservices
  family                   = "${var.project}-${each.key}"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "1024" # JVM + Oracle Free comparten el task; 512/1024 causaba OOM (ORA-01092, exit 137) en el arranque de Oracle
  memory                   = "3072"
  execution_role_arn       = data.aws_iam_role.lab.arn
  task_role_arn            = data.aws_iam_role.lab.arn

  volume {
    name = "oracle-data"
    efs_volume_configuration {
      file_system_id     = aws_efs_file_system.oracle[each.key].id
      root_directory     = "/"
      transit_encryption = "ENABLED"
      authorization_config {
        access_point_id = aws_efs_access_point.oracle[each.key].id
        iam             = "DISABLED"
      }
    }
  }

  container_definitions = jsonencode([
    {
      name  = each.key
      image = "docker.io/${var.docker_hub_user}/${each.key}:latest" # main ya tiene CI de Docker (docker-publish.yml publica :latest en cada push)
      repositoryCredentials = {
        credentialsParameter = aws_secretsmanager_secret.dockerhub.arn
      }
      portMappings = [{ containerPort = each.value.port, protocol = "tcp" }]
      # ECS arranca los contenedores del task en paralelo. Oracle tarda ~3 min en
      # el primer boot, así que la app intentaba crear el esquema contra una BD
      # que todavía no escuchaba; el error queda atrapado en un try/except que
      # solo loguea warning, y el servicio seguía vivo pero sin tablas
      # (ORA-00942 en cada query). Esperar a que el sidecar esté HEALTHY.
      dependsOn = [
        { containerName = "oracle", condition = "HEALTHY" },
      ]
      environment = concat(
        local.identity_env,
        [
          # RabbitMQ se resuelve a través del NLB interno (Cloud Map bloqueado en Learner Lab)
          { name = "RABBITMQ_HOST", value = aws_lb.internal.dns_name },
          { name = "RABBITMQ_PORT", value = "5672" },
          { name = "RABBITMQ_URLS", value = "${aws_lb.internal.dns_name}:5672" },
          { name = "RABBITMQ_SSL_ENABLED", value = "false" },
          # Usuario propio por servicio, creado por rabbitmq-bootstrap con
          # permisos mínimos (secrets.tf); la password va en secrets.
          # USERNAME/PASSWORD los lee gastos (Spring), USUARIO/CONTRASENA espacios.
          { name = "RABBITMQ_USERNAME", value = each.key },
          { name = "RABBITMQ_USUARIO", value = each.key },
          { name = "DB_HOST", value = "localhost" },
          { name = "DB_PORT", value = "1521" },
          # DB_NAME es el service name del DSN, no un nombre lógico: la imagen
          # gvenzl/oracle-free solo sirve la PDB FREEPDB1. Con "espacios_db"
          # (el valor viejo, de cuando se pensaba en RDS separadas) el connect
          # falla con ORA-12514, service name desconocido.
          { name = "DB_NAME", value = local.oracle_pdb },
          # DB_USERNAME, no DB_USER: es el nombre que leen las dos apps
          # (pydantic-settings en espacios, spring.datasource.username en gastos).
          { name = "DB_USERNAME", value = local.oracle_env[each.key].db_user },
          # Solo lo lee ms-gastos (Java/JDBC); el de espacios lo ignora.
          { name = "DB_URL", value = "jdbc:oracle:thin:@//localhost:1521/${local.oracle_pdb}" },
          { name = "EUREKA_USER", value = "admin" },
          { name = "EUREKA_HOST", value = aws_lb.internal.dns_name },
          { name = "EUREKA_PORT", value = "8761" },
        ],
        # Lo leen las dos apps FastAPI (pydantic-settings, kafka_bootstrap_servers); sin esto
        # caen a localhost:9092 y fallan con 'Unable connect to "localhost:9092"'.
        contains(local.kafka_clients, each.key) ? [
          { name = "KAFKA_BOOTSTRAP_SERVERS", value = local.kafka_bootstrap },
        ] : [],
        each.key == "ms-gastos-comunes" ? [
          { name = "SPRING_PROFILES_ACTIVE", value = "aws" },
          { name = "MANAGEMENT_HEALTH_RABBIT_ENABLED", value = "false" },
          # Con la credencial SMTP invalida, el indicador de mail deja /actuator/health en DOWN y
          # ECS mata la task cada ~10 min. El correo es una notificacion, no la salud del servicio.
          { name = "MANAGEMENT_HEALTH_MAIL_ENABLED", value = "false" },
          { name = "CONVIVO_ENTRA_CLAIMMAP_ADMIN", value = "administrador" },
          { name = "EUREKA_ENABLED", value = "false" },
          { name = "JAVA_TOOL_OPTIONS", value = "-Doracle.jdbc.timezoneAsRegion=false -Duser.timezone=UTC" },
        ] : [],
        [for k, v in lookup(var.service_env_vars, each.key, {}) : { name = k, value = v }]
      )
      secrets = concat(
        [
          { name = "DB_PASSWORD", valueFrom = aws_secretsmanager_secret.oracle_pwd[each.key].arn },
          { name = "ORACLE_PWD", valueFrom = aws_secretsmanager_secret.oracle_pwd[each.key].arn },
          { name = "EUREKA_PASSWORD", valueFrom = aws_secretsmanager_secret.discovery.arn },
          { name = "RABBITMQ_PASSWORD", valueFrom = aws_secretsmanager_secret.rabbitmq[each.key].arn },
          { name = "RABBITMQ_CONTRASENA", valueFrom = aws_secretsmanager_secret.rabbitmq[each.key].arn },
        ],
        each.key == "ms-gastos-comunes" ? [
          { name = "MAIL_PASSWORD", valueFrom = aws_secretsmanager_secret.mail_password.arn },
        ] : [],
        each.key == "ms-espacios-comunes" ? [
          { name = "SMTP_CLAVE", valueFrom = aws_secretsmanager_secret.mail_password.arn },
        ] : []
      )
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service[each.key].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "ecs"
        }
      }
      healthCheck = {
        command     = ["CMD-SHELL", "curl -f http://localhost:${each.value.port}${each.value.health_path} || exit 1"]
        interval    = 30
        timeout     = 10
        retries     = 3
        startPeriod = 120
      }
    },
    local.oracle_seed_containers[each.key],
    {
      name  = "oracle"
      image = "docker.io/gvenzl/oracle-free:23-slim-faststart"
      repositoryCredentials = {
        credentialsParameter = aws_secretsmanager_secret.dockerhub.arn
      }
      dependsOn = [
        { containerName = "oracle-seed", condition = "SUCCESS" },
      ]
      portMappings = [{ containerPort = 1521, protocol = "tcp" }]
      mountPoints = [
        { sourceVolume = "oracle-data", containerPath = "/opt/oracle/oradata" },
      ]
      # APP_USER: sin esto la imagen solo crea SYS/SYSTEM, y el usuario con el
      # que se conecta la app (espacios_user / gastos_user) no existe ->
      # ORA-01017 invalid username/password. gvenzl lo crea dentro de la PDB.
      environment = [
        { name = "APP_USER", value = local.oracle_env[each.key].db_user },
      ]
      secrets = [
        { name = "ORACLE_PASSWORD", valueFrom = aws_secretsmanager_secret.oracle_pwd[each.key].arn }, # requerido por la imagen gvenzl/oracle-free para el primer arranque
        # ponytail: misma password para SYS y para el usuario de app. La BD es un
        # sidecar en localhost del mismo task, no accesible desde afuera, así que
        # el blast radius es esa task. Separar en dos secrets si algún día la BD
        # deja de ser sidecar.
        { name = "APP_USER_PASSWORD", valueFrom = aws_secretsmanager_secret.oracle_pwd[each.key].arn },
        { name = "ORACLE_PWD", valueFrom = aws_secretsmanager_secret.oracle_pwd[each.key].arn }, # usado por el healthCheck (sqlplus sys/$ORACLE_PWD@...)
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service["oracle-${each.key}"].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "ecs"
        }
      }
      healthCheck = {
        # Comprueba que vuelva una fila de verdad, no el exit code de sqlplus:
        # sqlplus devuelve 0 aunque el login falle, así que el check anterior
        # daba HEALTHY a los ~87s (con la BD todavía cerrada) y el dependsOn de
        # la app esperaba sobre un falso positivo. Se conecta con el usuario de
        # aplicación a propósito: se crea al final del init, así que es la señal
        # exacta de "la BD ya sirve para la app".
        # healthcheck.sh es el que trae la propia imagen gvenzl (el que declara en
        # su HEALTHCHECK); sabe distinguir "instancia arriba" de "PDB abierta y
        # usable", cosa que un sqlplus suelto no hace: sqlplus devuelve 0 aunque
        # el login falle, y con ese falso positivo el dependsOn de la app
        # arrancaba contra una BD cerrada. Fallback por si cambia la ruta.
        command     = ["CMD-SHELL", "$ORACLE_BASE/healthcheck.sh || (echo 'SELECT 1 FROM DUAL;' | sqlplus -s -L system/$ORACLE_PASSWORD@localhost:1521/${local.oracle_pdb} | grep -q '^ *1$')"]
        interval    = 30
        timeout     = 15
        retries     = 5 # 300s de startPeriod (máximo que permite ECS) + 5x30s de reintentos = ~450s de margen para el primer boot
        startPeriod = 300
      }
    }
  ])
}

# ---------------------------------------------------------
# Kafka (broker unico KRaft) + Kafka UI
# ---------------------------------------------------------
locals {
  # Direccion que usan los clientes (apps y kafka-ui) y que el broker anuncia:
  # el NLB interno, no la IP de la task (cambia en cada deploy).
  kafka_bootstrap = "${aws_lb.internal.dns_name}:9092"

  # Apps de dominio que hablan con Kafka; ms-gastos-comunes no lo usa.
  kafka_clients = toset(["ms-espacios-comunes", "ms-condominios"])

  kafka_ui_user = "convivo-admin"

  # Mismos topicos y retencion que docker-compose.kafka.yml de ms-espacios-comunes
  # (3 particiones; historial 90 dias, alertas 7 dias), pero con factor de
  # replicacion 1: con un solo broker, RF 3 hace fallar el create con
  # InvalidReplicationFactorException. Las apps NO crean topicos (el broker corre con
  # auto-create apagado); solo los crea este sidecar.
  kafka_topicos = {
    "espacios.historial.v1" = 7776000000
    "espacios.alertas.v1"   = 604800000
  }

  # replace(...,"\r","") -- mismo motivo que rabbitmq_bootstrap_script: el .tf puede
  # tener CRLF y bash leeria "set -eu\r". Habla con el listener LOCAL (127.0.0.1:9094),
  # no con el NLB: no depende de que el target ya este healthy ni del hairpin del NLB.
  # Reintenta porque el sidecar arranca apenas el healthcheck del broker da HEALTHY.
  kafka_init_script = replace(<<-EOT
    set -eu
    BS=127.0.0.1:9094
    crear() { /opt/kafka/bin/kafka-topics.sh --bootstrap-server "$BS" --create --if-not-exists --topic "$1" --partitions 3 --replication-factor 1 --config "retention.ms=$2"; }
    for intento in 1 2 3 4 5 6; do
      %{~for topico, retencion in local.kafka_topicos}
      crear '${topico}' ${retencion} &&
      %{~endfor}
      break
      sleep 5
    done
    /opt/kafka/bin/kafka-topics.sh --bootstrap-server "$BS" --describe --exclude-internal
  EOT
  , "\r", "")
}

resource "aws_ecs_task_definition" "kafka" {
  family                   = "${var.project}-kafka"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  # Heap 1g (-Xms = -Xmx, sin redimensionar en caliente) para broker + controller KRaft
  # en el mismo proceso, con trafico de demo. Los 2048 MB de la task cubren, ademas del
  # heap, metaspace/threads/buffers (~400 MB) y el pico de las JVM cortas del healthcheck
  # y del sidecar kafka-init (heap 128m cada una). Con menos memoria el broker se
  # arriesga al OOM kill; 1024 de CPU es el minimo de Fargate que admite 2048 MB.
  cpu                = "1024"
  memory             = "2048"
  execution_role_arn = data.aws_iam_role.lab.arn
  task_role_arn      = data.aws_iam_role.lab.arn

  # Sin volumen EFS a proposito (decision del equipo): los datos viven en el disco
  # efimero de la task y se pierden al reiniciarla. kafka-init recrea los topicos, pero
  # los mensajes, offsets de consumer groups y outbox ya publicado no se recuperan.
  container_definitions = jsonencode([
    {
      name  = "kafka"
      image = "docker.io/apache/kafka:4.2.2"
      repositoryCredentials = {
        credentialsParameter = aws_secretsmanager_secret.dockerhub.arn
      }
      portMappings = [{ containerPort = 9092, protocol = "tcp" }]
      environment = [
        { name = "CLUSTER_ID", value = "Q29udml2b0thZmthMDAwMQ" }, # UUID base64 de 22 chars, fijo: el cluster se reformatea con el mismo id en cada arranque
        { name = "KAFKA_NODE_ID", value = "1" },
        { name = "KAFKA_PROCESS_ROLES", value = "broker,controller" },
        { name = "KAFKA_CONTROLLER_QUORUM_VOTERS", value = "1@localhost:9093" },
        { name = "KAFKA_CONTROLLER_LISTENER_NAMES", value = "CONTROLLER" },
        # CONTROLLER (9093) y LOCAL (9094) solo escuchan dentro de la task: el SG ni el NLB
        # los exponen. PLAINTEXT (9092) es el que alcanzan los clientes por el NLB y
        # anuncia el DNS del NLB. LOCAL sirve al healthcheck y a kafka-init, y es el
        # inter-broker para que ninguna conexion interna dependa de salir por el NLB.
        { name = "KAFKA_LISTENERS", value = "PLAINTEXT://0.0.0.0:9092,CONTROLLER://127.0.0.1:9093,LOCAL://127.0.0.1:9094" },
        { name = "KAFKA_ADVERTISED_LISTENERS", value = "PLAINTEXT://${local.kafka_bootstrap},LOCAL://127.0.0.1:9094" },
        { name = "KAFKA_LISTENER_SECURITY_PROTOCOL_MAP", value = "CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT,LOCAL:PLAINTEXT" },
        { name = "KAFKA_INTER_BROKER_LISTENER_NAME", value = "LOCAL" },
        { name = "KAFKA_LOG_DIRS", value = "/var/lib/kafka/data" },
        # Un solo broker: todo lo replicado a 1, o los topicos internos (__consumer_offsets,
        # transacciones) no se pueden crear y los consumer groups no arrancan.
        { name = "KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR", value = "1" },
        { name = "KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR", value = "1" },
        { name = "KAFKA_TRANSACTION_STATE_LOG_MIN_ISR", value = "1" },
        { name = "KAFKA_DEFAULT_REPLICATION_FACTOR", value = "1" },
        { name = "KAFKA_MIN_INSYNC_REPLICAS", value = "1" },
        { name = "KAFKA_GROUP_INITIAL_REBALANCE_DELAY_MS", value = "0" },
        { name = "KAFKA_AUTO_CREATE_TOPICS_ENABLE", value = "false" },
        { name = "KAFKA_HEAP_OPTS", value = "-Xms1g -Xmx1g" },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service["kafka"].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "ecs"
        }
      }
      healthCheck = {
        # kafka-broker-api-versions.sh habla el protocolo de verdad (un puerto abierto no
        # prueba que el broker atienda). Levanta otra JVM: el heap se acota en linea, si no
        # heredaria el -Xms1g/-Xmx1g del contenedor.
        command     = ["CMD-SHELL", "KAFKA_HEAP_OPTS='-Xms64m -Xmx128m' /opt/kafka/bin/kafka-broker-api-versions.sh --bootstrap-server 127.0.0.1:9094 > /dev/null 2>&1 || exit 1"]
        interval    = 30
        timeout     = 20
        retries     = 3
        startPeriod = 60
      }
    },
    {
      # Crea los topicos una vez que el broker responde; --if-not-exists lo hace
      # idempotente. essential=false: al terminar (exit 0) la task sigue viva.
      name       = "kafka-init"
      image      = "docker.io/apache/kafka:4.2.2"
      essential  = false
      entryPoint = ["bash", "-c"]
      command    = [local.kafka_init_script]
      dependsOn = [
        { containerName = "kafka", condition = "HEALTHY" },
      ]
      repositoryCredentials = {
        credentialsParameter = aws_secretsmanager_secret.dockerhub.arn
      }
      environment = [
        { name = "KAFKA_HEAP_OPTS", value = "-Xms64m -Xmx128m" },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service["kafka"].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "init"
        }
      }
    }
  ])
}

resource "aws_ecs_task_definition" "kafka_ui" {
  family                   = "${var.project}-kafka-ui"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "512"
  memory                   = "1024"
  execution_role_arn       = data.aws_iam_role.lab.arn
  task_role_arn            = data.aws_iam_role.lab.arn

  container_definitions = jsonencode([
    {
      name  = "kafka-ui"
      image = "docker.io/kafbat/kafka-ui:v1.3.0" # misma version que docker-compose.kafka.yml de ms-espacios-comunes
      repositoryCredentials = {
        credentialsParameter = aws_secretsmanager_secret.dockerhub.arn
      }
      portMappings = [{ containerPort = 8080, protocol = "tcp" }]
      environment = [
        { name = "KAFKA_CLUSTERS_0_NAME", value = "convivo" },
        { name = "KAFKA_CLUSTERS_0_BOOTSTRAPSERVERS", value = local.kafka_bootstrap },
        # Solo lectura: la consola es publica (detras de API Gateway, solo la protege su
        # login), asi que no debe poder crear/borrar topicos ni publicar mensajes.
        { name = "KAFKA_CLUSTERS_0_READONLY", value = "true" },
        { name = "DYNAMIC_CONFIG_ENABLED", value = "false" },
        { name = "AUTH_TYPE", value = "LOGIN_FORM" },
        { name = "SPRING_SECURITY_USER_NAME", value = local.kafka_ui_user },
        # API Gateway cuelga la consola de /kafka-ui sin reescribir el path.
        { name = "SERVER_SERVLET_CONTEXT_PATH", value = "/kafka-ui" },
        { name = "JAVA_OPTS", value = "-Xms128m -Xmx512m" },
      ]
      secrets = [
        { name = "SPRING_SECURITY_USER_PASSWORD", valueFrom = aws_secretsmanager_secret.kafka_ui.arn },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.service["kafka-ui"].name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "ecs"
        }
      }
      healthCheck = {
        command     = ["CMD-SHELL", "wget -q -O /dev/null http://localhost:8080/kafka-ui/actuator/health || exit 1"]
        interval    = 30
        timeout     = 10
        retries     = 3
        startPeriod = 120
      }
    }
  ])
}
