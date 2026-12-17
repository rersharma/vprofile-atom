
#!/bin/bash
set -Eeuo pipefail

# ==========================================
# SonarQube Community Build Installation
# Ubuntu 24.04 LTS
# ==========================================

SONAR_VERSION="26.12.0.136340"
SONAR_HOME="/opt/sonarqube"
SONAR_USER="sonar"
SONAR_GROUP="sonar"
DB_NAME="sonarqube"
DB_USER="sonar"
DB_PASSWORD_FILE="/root/sonarqube-db-password"
DOMAIN="_"

if [[ $EUID -ne 0 ]]; then
    echo "Please run this script as root."
    exit 1
fi

if [[ -d "$SONAR_HOME" ]]; then
    echo "Existing SonarQube installation found."
    echo "Please back it up before running this script."
    exit 1
fi

echo "Updating Ubuntu packages..."
apt-get update
apt-get install -y \
    openjdk-21-jdk \
    postgresql \
    postgresql-contrib \
    nginx \
    unzip \
    curl \
    openssl

# Java verification
java -version

# ==========================================
# 1. Linux Kernel Configuration
# ==========================================

cat >/etc/sysctl.d/99-sonarqube.conf <<EOF
vm.max_map_count=524288
fs.file-max=131072
EOF

sysctl --system

# ==========================================
# 2. Create SonarQube User
# ==========================================

if ! getent group "$SONAR_GROUP" >/dev/null; then
    groupadd "$SONAR_GROUP"
fi

if ! id "$SONAR_USER" >/dev/null 2>&1; then
    useradd \
        --system \
        --no-create-home \
        --gid "$SONAR_GROUP" \
        --shell /usr/sbin/nologin \
        "$SONAR_USER"
fi

# ==========================================
# 3. Configure PostgreSQL
# ==========================================

systemctl enable --now postgresql

DB_PASSWORD=$(openssl rand -hex 24)
printf '%s\n' "$DB_PASSWORD" > "$DB_PASSWORD_FILE"
chmod 600 "$DB_PASSWORD_FILE"

sudo -u postgres psql <<SQL
DO \$\$
BEGIN
    IF NOT EXISTS (
        SELECT FROM pg_catalog.pg_roles
        WHERE rolname = '${DB_USER}'
    ) THEN
        CREATE ROLE ${DB_USER} LOGIN;
    END IF;
END
\$\$;

ALTER ROLE ${DB_USER} WITH LOGIN PASSWORD '${DB_PASSWORD}';

SELECT 'CREATE DATABASE ${DB_NAME} OWNER ${DB_USER}'
WHERE NOT EXISTS (
    SELECT FROM pg_database WHERE datname = '${DB_NAME}'
) \gexec

ALTER DATABASE ${DB_NAME} OWNER TO ${DB_USER};
SQL

# ==========================================
# 4. Download Latest SonarQube
# ==========================================

cd /tmp

SONAR_ZIP="sonarqube-${SONAR_VERSION}.zip"
SONAR_URL="https://binaries.sonarsource.com/Distribution/sonarqube/${SONAR_ZIP}"

echo "Downloading SonarQube ${SONAR_VERSION}..."

curl -fL "$SONAR_URL" -o "$SONAR_ZIP"

unzip -q "$SONAR_ZIP" -d /opt/

mv "/opt/sonarqube-${SONAR_VERSION}" "$SONAR_HOME"

chown -R "$SONAR_USER:$SONAR_GROUP" "$SONAR_HOME"

# ==========================================
# 5. Configure SonarQube
# ==========================================

SONAR_CONFIG="$SONAR_HOME/conf/sonar.properties"

cat >> "$SONAR_CONFIG" <<EOF

# PostgreSQL Configuration
sonar.jdbc.username=${DB_USER}
sonar.jdbc.password=${DB_PASSWORD}
sonar.jdbc.url=jdbc:postgresql://127.0.0.1:5432/${DB_NAME}

# Web Configuration
sonar.web.host=127.0.0.1
sonar.web.port=9000

# Elasticsearch Configuration
sonar.search.javaOpts=-Xms512m -Xmx512m -XX:+HeapDumpOnOutOfMemoryError

# Logging
sonar.log.level=INFO
sonar.path.logs=logs
EOF

chown "$SONAR_USER:$SONAR_GROUP" "$SONAR_CONFIG"

# ==========================================
# 6. Configure System Limits
# ==========================================

cat >/etc/security/limits.d/99-sonarqube.conf <<EOF
sonar   -   nofile   131072
sonar   -   nproc    8192
EOF

# ==========================================
# 7. Configure Systemd Service
# ==========================================

cat >/etc/systemd/system/sonarqube.service <<EOF
[Unit]
Description=SonarQube Community Build
After=network.target postgresql.service
Wants=postgresql.service

[Service]
Type=forking

User=${SONAR_USER}
Group=${SONAR_GROUP}

ExecStart=${SONAR_HOME}/bin/linux-x86-64/sonar.sh start
ExecStop=${SONAR_HOME}/bin/linux-x86-64/sonar.sh stop

LimitNOFILE=131072
LimitNPROC=8192

Restart=on-failure
RestartSec=10

TimeoutStartSec=300
TimeoutStopSec=300

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable sonarqube

# ==========================================
# 8. Configure Nginx Reverse Proxy
# ==========================================

cat >/etc/nginx/sites-available/sonarqube <<EOF
server {
    listen 80;
    server_name ${DOMAIN};

    access_log /var/log/nginx/sonar.access.log;
    error_log /var/log/nginx/sonar.error.log;

    client_max_body_size 100M;

    location / {
        proxy_pass http://127.0.0.1:9000;
        proxy_http_version 1.1;

        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        proxy_read_timeout 300;
        proxy_send_timeout 300;
    }
}
EOF

ln -sfn \
    /etc/nginx/sites-available/sonarqube \
    /etc/nginx/sites-enabled/sonarqube

rm -f /etc/nginx/sites-enabled/default

nginx -t
systemctl enable nginx
systemctl restart nginx

# ==========================================
# 9. Start SonarQube
# ==========================================

systemctl start sonarqube

echo "Waiting for SonarQube startup..."

for i in {1..60}; do
    if curl -fsS http://127.0.0.1:9000/api/system/status >/dev/null; then
        break
    fi
    sleep 10
done

# ==========================================
# 10. Firewall
# ==========================================

if command -v ufw >/dev/null 2>&1; then
    ufw allow 80/tcp
    ufw allow 443/tcp
fi

# ==========================================
# 11. Installation Summary
# ==========================================

echo ""
echo "=========================================="
echo " SonarQube Installation Completed"
echo "=========================================="

echo "SonarQube Version: ${SONAR_VERSION}"
echo "Java Version:"
java -version

echo ""
echo "SonarQube URL: http://SERVER-IP"
echo "Internal URL: http://127.0.0.1:9000"
echo "Database: ${DB_NAME}"
echo "Database User: ${DB_USER}"
echo "Database Password saved in: ${DB_PASSWORD_FILE}"

echo ""
echo "Check service:"
systemctl status sonarqube --no-pager || true

echo ""
echo "Check logs:"
echo "journalctl -u sonarqube -f"
echo "tail -f ${SONAR_HOME}/logs/sonar.log"
echo ""
