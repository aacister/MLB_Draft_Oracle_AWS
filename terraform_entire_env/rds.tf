# Private Postgres + a credentials secret in the same JSON shape the app already reads.
# Destroy leaves nothing behind: no final snapshot, no secret recovery window.

resource "random_password" "db" {
  length  = 24
  special = false
}

resource "aws_db_subnet_group" "db" {
  name       = "${var.name}-db"
  subnet_ids = aws_subnet.private[*].id
}

resource "aws_db_instance" "main" {
  identifier                 = "${var.name}-postgres"
  engine                     = "postgres"
  engine_version             = "15"
  instance_class             = "db.t4g.micro"
  allocated_storage          = 20
  storage_type               = "gp3"
  storage_encrypted          = true
  db_name                    = "mlbdraftoracle"
  username                   = "mlb_admin"
  password                   = random_password.db.result
  db_subnet_group_name       = aws_db_subnet_group.db.name
  vpc_security_group_ids     = [aws_security_group.db.id]
  publicly_accessible        = false # the old one was open to the internet
  multi_az                   = false
  backup_retention_period    = 0
  skip_final_snapshot        = true
  deletion_protection        = false
  auto_minor_version_upgrade = true
  apply_immediately          = true

  lifecycle { ignore_changes = [engine_version] }
}

resource "aws_secretsmanager_secret" "db" {
  name                    = "${var.name}-db-credentials"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "db" {
  secret_id = aws_secretsmanager_secret.db.id
  secret_string = jsonencode({
    username             = aws_db_instance.main.username
    password             = random_password.db.result
    engine               = "postgres"
    host                 = aws_db_instance.main.address
    port                 = 5432
    dbname               = aws_db_instance.main.db_name
    dbInstanceIdentifier = aws_db_instance.main.identifier
  })
}
