#!/bin/bash
set -euo pipefail

# =============================================================================
# Rolling Deploy Script for Batuara.net on Oracle Cloud (OCI)
# 
# This script performs a safe rolling update:
# 1. Pulls latest code from GitHub
# 2. Rebuilds and restarts containers ONE AT A TIME
# 3. Validates health after each container restart
# 4. NEVER touches the PostgreSQL database container
# 5. Connects nginx-proxy to the application Docker network
# 6. Rolls back on failure
#
# Required env vars: DB_PASSWORD, JWT_SECRET
# Optional env vars: GITHUB_SHA (for tagging)
# =============================================================================

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info() { echo -e "${BLUE}[INFO]${NC} $(date '+%H:%M:%S') $1"; }
log_success() { echo -e "${GREEN}[OK]${NC} $(date '+%H:%M:%S') $1"; }
log_warning() { echo -e "${YELLOW}[WARN]${NC} $(date '+%H:%M:%S') $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $(date '+%H:%M:%S') $1"; }

# Configuration
PROJECT_DIR="/var/www/batuara_net/Batuara.net"
COMPOSE_FILE="scripts/docker/docker-compose.production.yml"
REPO_URL="https://github.com/guelfi/Batuara.net.git"
BRANCH="master"
GITHUB_SHA="${GITHUB_SHA:-latest}"

# Timeouts
HEALTH_TIMEOUT=120  # seconds to wait for health check
HEALTH_INTERVAL=5   # seconds between health checks

# Track deployment state for rollback
DEPLOY_STATE="init"
PREVIOUS_COMMIT=""

# =============================================================================
# Helper Functions
# =============================================================================

wait_for_healthy() {
    local container_name=$1
    local check_url=$2
    local timeout=${3:-$HEALTH_TIMEOUT}
    local elapsed=0

    log_info "Waiting for $container_name to become healthy (timeout: ${timeout}s)..."

    while [ $elapsed -lt $timeout ]; do
        # Check if container is running
        if ! docker ps --format '{{.Names}}' | grep -q "^${container_name}$"; then
            log_warning "$container_name is not running yet..."
            sleep $HEALTH_INTERVAL
            elapsed=$((elapsed + HEALTH_INTERVAL))
            continue
        fi

        # Check health endpoint if provided
        if [ -n "$check_url" ]; then
            if curl -sf --max-time 5 "$check_url" > /dev/null 2>&1; then
                log_success "$container_name is healthy!"
                return 0
            fi
        else
            # For containers without health URL, check Docker health status
            local status
            status=$(docker inspect --format='{{.State.Health.Status}}' "$container_name" 2>/dev/null || echo "unknown")
            if [ "$status" = "healthy" ]; then
                log_success "$container_name is healthy!"
                return 0
            fi
            # If no health check configured, just check if running
            if [ "$status" = "unknown" ]; then
                local state
                state=$(docker inspect --format='{{.State.Status}}' "$container_name" 2>/dev/null || echo "unknown")
                if [ "$state" = "running" ]; then
                    log_success "$container_name is running!"
                    return 0
                fi
            fi
        fi

        sleep $HEALTH_INTERVAL
        elapsed=$((elapsed + HEALTH_INTERVAL))
        log_info "  ... waiting ($elapsed/${timeout}s)"
    done

    log_error "$container_name failed to become healthy after ${timeout}s"
    return 1
}

rollback() {
    log_error "DEPLOYMENT FAILED - Rolling back..."

    if [ -n "$PREVIOUS_COMMIT" ] && [ "$PREVIOUS_COMMIT" != "none" ]; then
        cd "$PROJECT_DIR"
        log_info "Reverting to previous commit: $PREVIOUS_COMMIT"
        git checkout "$PREVIOUS_COMMIT" -- . 2>/dev/null || true

        # Rebuild all services (except db)
        $COMPOSE_CMD --env-file .env.production -f "$COMPOSE_FILE" up -d --build --no-deps publicwebsite admindashboard api 2>/dev/null || true

        log_warning "Rollback attempted. Check container status manually."
    else
        log_warning "No previous commit to rollback to. Manual intervention required."
    fi

    exit 1
}

# =============================================================================
# Main Deploy Flow
# =============================================================================

echo ""
echo "============================================="
echo "  Batuara.net - Rolling Deploy"
echo "  $(date)"
echo "  Commit: ${GITHUB_SHA:0:8}"
echo "============================================="
echo ""

# Validate required env vars
if [ -z "${DB_PASSWORD:-}" ]; then
    log_error "DB_PASSWORD is not set!"
    exit 1
fi

if [ -z "${JWT_SECRET:-}" ]; then
    log_error "JWT_SECRET is not set!"
    exit 1
fi

# --- Step 1: Ensure project directory exists and pull latest code ---
DEPLOY_STATE="pull"
log_info "Step 1: Pulling latest code..."

if [ ! -d "$PROJECT_DIR" ]; then
    log_info "Project directory not found. Cloning..."
    mkdir -p "$(dirname "$PROJECT_DIR")"
    cd "$(dirname "$PROJECT_DIR")"
    git clone -b "$BRANCH" "$REPO_URL" "$(basename "$PROJECT_DIR")"
    cd "$PROJECT_DIR"
    PREVIOUS_COMMIT="none"
else
    cd "$PROJECT_DIR"
    PREVIOUS_COMMIT=$(git rev-parse HEAD 2>/dev/null || echo "none")
    log_info "Previous commit: ${PREVIOUS_COMMIT:0:8}"

    git fetch origin "$BRANCH"
    git reset --hard "origin/$BRANCH"
fi

if [ "$GITHUB_SHA" != "latest" ]; then
    if git cat-file -e "${GITHUB_SHA}^{commit}" 2>/dev/null; then
        git reset --hard "$GITHUB_SHA"
    else
        log_warning "GITHUB_SHA '${GITHUB_SHA:0:8}' não encontrado localmente após fetch. Prosseguindo com origin/$BRANCH."
    fi
fi

log_success "Code updated to: $(git log -1 --oneline)"

# --- Step 2: Write .env.production ---
DEPLOY_STATE="env"
log_info "Step 2: Configuring environment..."

WHATSAPP_ENV_FILE="$PROJECT_DIR/scripts/docker/.env.whatsapp"
WHATSAPP_API_KEY=""
WHATSAPP_PROVIDER="EvolutionApi"
META_ACCESS_TOKEN=""
META_PHONE_NUMBER_ID=""
META_WEBHOOK_VERIFY_TOKEN=""
if [ -f "$WHATSAPP_ENV_FILE" ]; then
    # Keep the WhatsApp provider secrets on the OCI host; do not require storing them in GitHub secrets.
    set -a
    # shellcheck disable=SC1090
    source "$WHATSAPP_ENV_FILE"
    set +a
    WHATSAPP_API_KEY="${AUTHENTICATION_API_KEY:-}"
fi

if [ "$WHATSAPP_PROVIDER" = "MetaCloud" ]; then
    if [ -n "$META_ACCESS_TOKEN" ] && [ -n "$META_PHONE_NUMBER_ID" ]; then
        WHATSAPP_ENABLED="true"
    else
        WHATSAPP_ENABLED="false"
        log_warning "Meta Cloud credentials not found at $WHATSAPP_ENV_FILE. WhatsApp sending will remain disabled."
    fi
elif [ -n "$WHATSAPP_API_KEY" ]; then
    WHATSAPP_ENABLED="true"
else
    WHATSAPP_ENABLED="false"
    log_warning "Evolution API key not found at $WHATSAPP_ENV_FILE. WhatsApp sending will remain disabled."
fi

cat > "$PROJECT_DIR/.env.production" <<EOF
DB_PASSWORD=${DB_PASSWORD}
JWT_SECRET=${JWT_SECRET}
DB_NAME=batuara_db
ENVIRONMENT=Production
ASPNETCORE_ENVIRONMENT=Production
COMPOSE_PROJECT_NAME=batuara-net
PROJECT_NAME=batuara
DOCKER_NETWORK=batuara-network
DOCKER_SUBNET=172.20.0.0/16
VOLUME_PREFIX=batuara
IMAGE_TAG=${GITHUB_SHA:0:8}
PUBLIC_WEBSITE_PORT=3000
PUBLIC_WEBSITE_BIND_IP=0.0.0.0
ADMIN_DASHBOARD_PORT=3001
ADMIN_DASHBOARD_BIND_IP=0.0.0.0
API_PORT=3003
API_BIND_IP=0.0.0.0
REACT_APP_API_URL=/batuara-api/api
ENABLE_GLOBAL_PRUNE=false
WHATSAPP_PROVIDER=${WHATSAPP_PROVIDER}
WHATSAPP_ENABLED=${WHATSAPP_ENABLED}
WHATSAPP_BASE_URL=http://batuara-evolution-api:8080
WHATSAPP_API_KEY=${WHATSAPP_API_KEY}
WHATSAPP_INSTANCE_NAME=batuara-casa
WHATSAPP_ALLOWED_RECIPIENTS=
WHATSAPP_ACCESS_TOKEN=${META_ACCESS_TOKEN}
GOOGLE_AI_API_KEY=${GOOGLE_AI_API_KEY:-}
WHATSAPP_PHONE_NUMBER_ID=${META_PHONE_NUMBER_ID}
WHATSAPP_WEBHOOK_VERIFY_TOKEN=${META_WEBHOOK_VERIFY_TOKEN}
WHATSAPP_APP_SECRET=${META_APP_SECRET:-}
WHATSAPP_CONTACT_RESPONSE_TEMPLATE_NAME=${WHATSAPP_CONTACT_RESPONSE_TEMPLATE_NAME:-casa_contact_reply}
WHATSAPP_CONTACT_RESPONSE_TEMPLATE_INCLUDES_NAME=${WHATSAPP_CONTACT_RESPONSE_TEMPLATE_INCLUDES_NAME:-false}
ADMIN_NOTIFICATION_ENABLED=${ADMIN_NOTIFICATION_ENABLED:-false}
ADMIN_NOTIFICATION_PHONE=${ADMIN_NOTIFICATION_PHONE:-}
ADMIN_NOTIFICATION_DIGEST_HOUR=${ADMIN_NOTIFICATION_DIGEST_HOUR:-19}
CONTRIBUTION_REMINDERS_ENABLED=false
CONTRIBUTION_REMINDERS_INTERVAL_MINUTES=15
CONTRIBUTION_REMINDERS_DAYS_BEFORE_DUE=2
CONTRIBUTION_REMINDERS_MAX_MESSAGES_PER_RUN=1
CONTRIBUTION_REMINDERS_RETRY_INTERVAL_MINUTES=60
CONTRIBUTION_REMINDERS_MAX_ATTEMPTS=3
EOF

log_success "Environment configured"

# --- Step 3: Ensure database is running (NEVER rebuild) ---
DEPLOY_STATE="db"
log_info "Step 3: Ensuring database is running..."

# Use the compose command available on the system
COMPOSE_CMD="docker compose"
if ! docker compose version > /dev/null 2>&1; then
    COMPOSE_CMD="docker-compose"
fi

# Start ONLY the db service if it's not running
DB_CONTAINER="${COMPOSE_PROJECT_NAME:-batuara-net}-db"
if docker ps --format '{{.Names}}' | grep -q "^${DB_CONTAINER}$"; then
    log_success "Database container is already running - not touching it"
else
    log_info "Database container not running. Starting it..."
    $COMPOSE_CMD --env-file .env.production -f "$COMPOSE_FILE" up -d db
    wait_for_healthy "$DB_CONTAINER" "" 60
fi

# --- Step 3.5: Apply pending database migrations ---
DEPLOY_STATE="migrations"
log_info "Step 3.5: Applying pending database migrations..."

DB_CONTAINER="${COMPOSE_PROJECT_NAME:-batuara-net}-db"
DB_USER="${PROJECT_NAME:-batuara}_user"
DB_NAME="${DB_NAME:-batuara_db}"

apply_migration() {
    local migration_id=$1
    local sql=$2
    local applied
    # Falha ruidosa: se nao der para consultar o historico, NAO assume "0" (reaplicaria migration)
    if ! applied=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -tAc \
        "SELECT COUNT(*) FROM batuara.\"__EFMigrationsHistory\" WHERE \"MigrationId\"='${migration_id}';"); then
        migration_failed "$migration_id" "nao foi possivel consultar batuara.__EFMigrationsHistory"
    fi
    if [ "${applied//[[:space:]]/}" = "0" ]; then
        log_info "  Applying migration: $migration_id"
        # Uma unica transacao (-1) com ON_ERROR_STOP: o SQL e o registro no historico
        # entram juntos ou nao entram; stderr do psql fica visivel no log do deploy.
        if ! printf '%s\nINSERT INTO batuara."__EFMigrationsHistory" ("MigrationId", "ProductVersion") VALUES (%s, %s) ON CONFLICT DO NOTHING;\n' \
            "$sql" "'${migration_id}'" "'10.0.0'" \
            | docker exec -i "$DB_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -1 -q; then
            migration_failed "$migration_id" "erro ao executar o SQL (transacao revertida)"
        fi
        log_success "  Migration applied: $migration_id"
    else
        log_info "  Migration already applied: $migration_id (skipping)"
    fi
}

migration_failed() {
    log_error "Migration $1 FALHOU: $2"
    log_error "Deploy abortado ANTES de recriar os containers; a versao anterior segue no ar."
    exit 1
}

apply_migration "20260623140000_AddIsReadToContactMessages" \
    "ALTER TABLE batuara.\"ContactMessages\" ADD COLUMN IF NOT EXISTS \"IsRead\" boolean NOT NULL DEFAULT false; CREATE INDEX IF NOT EXISTS \"IX_ContactMessages_IsRead\" ON batuara.\"ContactMessages\" (\"IsRead\");"

apply_migration "20260708020346_AddMemberLoginCodes" \
    "CREATE TABLE IF NOT EXISTS batuara.\"MemberLoginCodes\" (\"Id\" integer GENERATED BY DEFAULT AS IDENTITY, \"HouseMemberId\" integer NOT NULL, \"CodeHash\" character varying(500) NOT NULL, \"ExpiresAt\" timestamp with time zone NOT NULL, \"Attempts\" integer NOT NULL, \"ConsumedAt\" timestamp with time zone NULL, \"CreatedByIp\" character varying(80) NULL, \"CreatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"UpdatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"IsActive\" boolean NOT NULL DEFAULT true, CONSTRAINT \"PK_MemberLoginCodes\" PRIMARY KEY (\"Id\"), CONSTRAINT \"FK_MemberLoginCodes_HouseMembers_HouseMemberId\" FOREIGN KEY (\"HouseMemberId\") REFERENCES batuara.\"HouseMembers\" (\"Id\") ON DELETE CASCADE); CREATE INDEX IF NOT EXISTS \"IX_MemberLoginCodes_ConsumedAt\" ON batuara.\"MemberLoginCodes\" (\"ConsumedAt\"); CREATE INDEX IF NOT EXISTS \"IX_MemberLoginCodes_HouseMemberId_ExpiresAt\" ON batuara.\"MemberLoginCodes\" (\"HouseMemberId\", \"ExpiresAt\");"

apply_migration "20260708130000_AddRecurringContributionAndWhatsAppContact" \
    "ALTER TABLE batuara.\"HouseMemberContributions\" ADD COLUMN IF NOT EXISTS \"IsRecurring\" boolean NOT NULL DEFAULT false; ALTER TABLE batuara.\"HouseMemberContributions\" ADD COLUMN IF NOT EXISTS \"AllowWhatsAppReminder\" boolean NOT NULL DEFAULT false; ALTER TABLE batuara.\"HouseMemberContributions\" ADD COLUMN IF NOT EXISTS \"ReminderSentAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"HouseMemberContributions\" ADD COLUMN IF NOT EXISTS \"ReminderLastAttemptAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"HouseMemberContributions\" ADD COLUMN IF NOT EXISTS \"ReminderAttemptCount\" integer NOT NULL DEFAULT 0; CREATE INDEX IF NOT EXISTS \"IX_HouseMemberContributions_Status_AllowWhatsAppReminder_DueDate_ReminderSentAt\" ON batuara.\"HouseMemberContributions\" (\"Status\", \"AllowWhatsAppReminder\", \"DueDate\", \"ReminderSentAt\"); ALTER TABLE batuara.\"ContactMessages\" ADD COLUMN IF NOT EXISTS \"WantsWhatsAppResponse\" boolean NOT NULL DEFAULT false; ALTER TABLE batuara.\"ContactMessages\" ADD COLUMN IF NOT EXISTS \"WhatsAppResponseSentAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"ContactMessages\" ADD COLUMN IF NOT EXISTS \"WhatsAppResponseText\" character varying(2000) NULL; CREATE INDEX IF NOT EXISTS \"IX_ContactMessages_WantsWhatsAppResponse_WhatsAppResponseSentAt\" ON batuara.\"ContactMessages\" (\"WantsWhatsAppResponse\", \"WhatsAppResponseSentAt\");"

apply_migration "20260714023835_AddWhatsAppMessageHistory" \
    "ALTER TABLE batuara.\"ContactMessages\" ALTER COLUMN \"Email\" TYPE text; CREATE TABLE IF NOT EXISTS batuara.\"WhatsAppMessages\" (\"Id\" integer GENERATED BY DEFAULT AS IDENTITY, \"ContactMessageId\" integer NOT NULL, \"MessageId\" character varying(100) NOT NULL, \"SenderPhone\" character varying(50) NOT NULL, \"RecipientPhone\" character varying(50) NOT NULL, \"Body\" character varying(5000) NOT NULL, \"IsFromMe\" boolean NOT NULL, \"SentAt\" timestamp with time zone NOT NULL, \"CreatedAt\" timestamp with time zone NOT NULL, \"UpdatedAt\" timestamp with time zone NOT NULL, \"IsActive\" boolean NOT NULL, CONSTRAINT \"PK_WhatsAppMessages\" PRIMARY KEY (\"Id\"), CONSTRAINT \"FK_WhatsAppMessages_ContactMessages_ContactMessageId\" FOREIGN KEY (\"ContactMessageId\") REFERENCES batuara.\"ContactMessages\" (\"Id\") ON DELETE CASCADE); CREATE INDEX IF NOT EXISTS \"IX_WhatsAppMessages_ContactMessageId\" ON batuara.\"WhatsAppMessages\" (\"ContactMessageId\"); CREATE UNIQUE INDEX IF NOT EXISTS \"IX_WhatsAppMessages_MessageId\" ON batuara.\"WhatsAppMessages\" (\"MessageId\"); CREATE INDEX IF NOT EXISTS \"IX_WhatsAppMessages_SenderPhone\" ON batuara.\"WhatsAppMessages\" (\"SenderPhone\");"

apply_migration "20260715213401_AddRegistrationToEvents" \
    "ALTER TABLE batuara.\"Events\" ADD COLUMN IF NOT EXISTS \"RequiresRegistration\" boolean NOT NULL DEFAULT false; ALTER TABLE batuara.\"Events\" ADD COLUMN IF NOT EXISTS \"MaxCapacity\" integer NULL; INSERT INTO batuara.\"Events\" (\"Title\", \"Description\", \"Date\", \"StartTime\", \"EndTime\", \"Type\", \"Location\", \"ImageUrl\", \"card_color\", \"IsActive\", \"CreatedAt\", \"UpdatedAt\", \"RequiresRegistration\", \"MaxCapacity\") SELECT \"Description\", COALESCE(\"Observations\", ''), \"Date\", \"StartTime\", \"EndTime\", CASE \"Type\" WHEN 3 THEN 5 WHEN 4 THEN 6 WHEN 5 THEN 1 END, 'Casa de Caridade Caboclo Batuara', NULL, NULL, \"IsActive\", \"CreatedAt\", \"UpdatedAt\", \"RequiresRegistration\", \"MaxCapacity\" FROM batuara.\"CalendarAttendances\" WHERE \"Type\" IN (3, 4, 5); DELETE FROM batuara.\"CalendarAttendances\" WHERE \"Type\" IN (3, 4, 5);"

apply_migration "20260916010000_RemoveViewerAddUserHouseMember" \
    "UPDATE batuara.users SET role = 2 WHERE role = 3; UPDATE batuara.users SET role = 3 WHERE role = 4; ALTER TABLE batuara.users ADD COLUMN IF NOT EXISTS house_member_id integer NULL; UPDATE batuara.users u SET house_member_id = hm.\"Id\" FROM batuara.\"HouseMembers\" hm WHERE u.house_member_id IS NULL AND hm.\"Email\" IS NOT NULL AND lower(u.email) = lower(hm.\"Email\"); UPDATE batuara.users SET house_member_id = 57 WHERE house_member_id IS NULL AND lower(email) IN ('guelfi@msn.com', 'admin@batuara.org.br') AND EXISTS (SELECT 1 FROM batuara.\"HouseMembers\" WHERE \"Id\" = 57); UPDATE batuara.users SET house_member_id = 103 WHERE house_member_id IS NULL AND lower(email) = 'douglas@batuara.org.br' AND EXISTS (SELECT 1 FROM batuara.\"HouseMembers\" WHERE \"Id\" = 103); UPDATE batuara.users SET house_member_id = 68 WHERE house_member_id IS NULL AND lower(email) = 'madalena@batuara.org.br' AND EXISTS (SELECT 1 FROM batuara.\"HouseMembers\" WHERE \"Id\" = 68); UPDATE batuara.users SET house_member_id = 114 WHERE house_member_id IS NULL AND lower(email) = 'pepe@batuara.org.br' AND EXISTS (SELECT 1 FROM batuara.\"HouseMembers\" WHERE \"Id\" = 114); UPDATE batuara.users SET house_member_id = 30 WHERE house_member_id IS NULL AND lower(email) IN ('thaisy@batuara.org.br', 'taisy@batuara.org.br') AND EXISTS (SELECT 1 FROM batuara.\"HouseMembers\" WHERE \"Id\" = 30); UPDATE batuara.users SET house_member_id = 49 WHERE house_member_id IS NULL AND lower(email) = 'carol@batuara.org.br' AND EXISTS (SELECT 1 FROM batuara.\"HouseMembers\" WHERE \"Id\" = 49); CREATE INDEX IF NOT EXISTS \"IX_users_house_member_id\" ON batuara.users (house_member_id); DO \$\$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'FK_users_HouseMembers_house_member_id') THEN ALTER TABLE batuara.users ADD CONSTRAINT \"FK_users_HouseMembers_house_member_id\" FOREIGN KEY (house_member_id) REFERENCES batuara.\"HouseMembers\" (\"Id\") ON DELETE RESTRICT; END IF; END \$\$;"

apply_migration "20260916020000_AddContentVisibilityFlags" \
    "ALTER TABLE batuara.\"SiteSettings\" ADD COLUMN IF NOT EXISTS \"OrixasVisibility\" integer NOT NULL DEFAULT 0; ALTER TABLE batuara.\"SiteSettings\" ADD COLUMN IF NOT EXISTS \"GuidesVisibility\" integer NOT NULL DEFAULT 0; ALTER TABLE batuara.\"SiteSettings\" ADD COLUMN IF NOT EXISTS \"UmbandaLinesVisibility\" integer NOT NULL DEFAULT 0; ALTER TABLE batuara.\"SiteSettings\" ADD COLUMN IF NOT EXISTS \"PrayersVisibility\" integer NOT NULL DEFAULT 0;"

apply_migration "20261107041925_AddAdminDigestState" \
    "CREATE TABLE IF NOT EXISTS batuara.\"AdminDigestStates\" (\"Id\" integer GENERATED BY DEFAULT AS IDENTITY, \"Key\" character varying(100) NOT NULL, \"LastSentAt\" timestamp with time zone NOT NULL, \"LastSentCount\" integer NOT NULL, \"CreatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"UpdatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"IsActive\" boolean NOT NULL DEFAULT true, CONSTRAINT \"PK_AdminDigestStates\" PRIMARY KEY (\"Id\")); CREATE UNIQUE INDEX IF NOT EXISTS \"IX_AdminDigestStates_Key\" ON batuara.\"AdminDigestStates\" (\"Key\");"

apply_migration "20260623120000_UnifyDescriptionFields" \
    "DO \$\$ BEGIN IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='batuara' AND table_name='Orixas' AND column_name='Origin') THEN UPDATE batuara.\"Orixas\" SET \"Description\" = CONCAT_WS(E'\\n\\n', NULLIF(TRIM(\"Description\"), ''), NULLIF(TRIM(\"Origin\"), ''), NULLIF(TRIM(\"BatuaraTeaching\"), '')); ALTER TABLE batuara.\"Orixas\" ALTER COLUMN \"Description\" TYPE character varying(10000); ALTER TABLE batuara.\"Orixas\" DROP COLUMN \"Origin\"; ALTER TABLE batuara.\"Orixas\" DROP COLUMN \"BatuaraTeaching\"; END IF; IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='batuara' AND table_name='UmbandaLines' AND column_name='Characteristics') THEN UPDATE batuara.\"UmbandaLines\" SET \"Description\" = CONCAT_WS(E'\\n\\n', NULLIF(TRIM(\"Description\"), ''), NULLIF(TRIM(\"Characteristics\"), ''), NULLIF(TRIM(\"BatuaraInterpretation\"), '')); ALTER TABLE batuara.\"UmbandaLines\" ALTER COLUMN \"Description\" TYPE character varying(15000); ALTER TABLE batuara.\"UmbandaLines\" DROP COLUMN \"Characteristics\"; ALTER TABLE batuara.\"UmbandaLines\" DROP COLUMN \"BatuaraInterpretation\"; END IF; END \$\$;"

apply_migration "20261107051757_AddBingoEvents" \
    "CREATE TABLE IF NOT EXISTS batuara.\"BingoEvents\" (\"Id\" integer GENERATED BY DEFAULT AS IDENTITY, \"Name\" character varying(150) NOT NULL, \"EventDate\" timestamp with time zone NOT NULL, \"Status\" character varying(20) NOT NULL, \"IsTest\" boolean NOT NULL, \"CloseAllRequested\" boolean NOT NULL, \"OpenedAt\" timestamp with time zone NULL, \"ClosedAt\" timestamp with time zone NULL, \"CreatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"UpdatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"IsActive\" boolean NOT NULL DEFAULT true, CONSTRAINT \"PK_BingoEvents\" PRIMARY KEY (\"Id\")); CREATE TABLE IF NOT EXISTS batuara.\"BingoMenuItems\" (\"Id\" integer GENERATED BY DEFAULT AS IDENTITY, \"EventId\" integer NOT NULL, \"Name\" character varying(150) NOT NULL, \"UnitPrice\" numeric(10,2) NOT NULL, \"IsAvailable\" boolean NOT NULL, \"SortOrder\" integer NOT NULL, \"CreatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"UpdatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"IsActive\" boolean NOT NULL DEFAULT true, CONSTRAINT \"PK_BingoMenuItems\" PRIMARY KEY (\"Id\"), CONSTRAINT \"FK_BingoMenuItems_BingoEvents_EventId\" FOREIGN KEY (\"EventId\") REFERENCES batuara.\"BingoEvents\" (\"Id\") ON DELETE RESTRICT); CREATE TABLE IF NOT EXISTS batuara.\"BingoTables\" (\"Id\" integer GENERATED BY DEFAULT AS IDENTITY, \"EventId\" integer NOT NULL, \"Number\" integer NOT NULL, \"CreatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"UpdatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"IsActive\" boolean NOT NULL DEFAULT true, CONSTRAINT \"PK_BingoTables\" PRIMARY KEY (\"Id\"), CONSTRAINT \"FK_BingoTables_BingoEvents_EventId\" FOREIGN KEY (\"EventId\") REFERENCES batuara.\"BingoEvents\" (\"Id\") ON DELETE RESTRICT); CREATE TABLE IF NOT EXISTS batuara.\"BingoTabs\" (\"Id\" uuid NOT NULL, \"EventId\" integer NOT NULL, \"TableNumber\" integer NOT NULL, \"CustomerName\" character varying(100) NOT NULL, \"Phone\" character varying(20) NULL, \"Status\" character varying(20) NOT NULL, \"PaymentMethod\" character varying(20) NULL, \"PaidAt\" timestamp with time zone NULL, \"PaidByHouseMemberId\" integer NULL, \"LinkSentAt\" timestamp with time zone NULL, \"LinkLastAttemptAt\" timestamp with time zone NULL, \"CreatedAt\" timestamp with time zone NOT NULL, \"UpdatedAt\" timestamp with time zone NOT NULL, CONSTRAINT \"PK_BingoTabs\" PRIMARY KEY (\"Id\"), CONSTRAINT \"FK_BingoTabs_BingoEvents_EventId\" FOREIGN KEY (\"EventId\") REFERENCES batuara.\"BingoEvents\" (\"Id\") ON DELETE RESTRICT); CREATE TABLE IF NOT EXISTS batuara.\"BingoWaiters\" (\"Id\" integer GENERATED BY DEFAULT AS IDENTITY, \"EventId\" integer NOT NULL, \"HouseMemberId\" integer NOT NULL, \"LastSeenAt\" timestamp with time zone NULL, \"CreatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"UpdatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"IsActive\" boolean NOT NULL DEFAULT true, CONSTRAINT \"PK_BingoWaiters\" PRIMARY KEY (\"Id\"), CONSTRAINT \"FK_BingoWaiters_BingoEvents_EventId\" FOREIGN KEY (\"EventId\") REFERENCES batuara.\"BingoEvents\" (\"Id\") ON DELETE RESTRICT, CONSTRAINT \"FK_BingoWaiters_HouseMembers_HouseMemberId\" FOREIGN KEY (\"HouseMemberId\") REFERENCES batuara.\"HouseMembers\" (\"Id\") ON DELETE CASCADE); CREATE TABLE IF NOT EXISTS batuara.\"BingoOrderItems\" (\"Id\" integer GENERATED BY DEFAULT AS IDENTITY, \"TabId\" uuid NOT NULL, \"MenuItemId\" integer NOT NULL, \"ItemName\" character varying(150) NOT NULL, \"UnitPrice\" numeric(10,2) NOT NULL, \"Quantity\" integer NOT NULL, \"Status\" character varying(20) NOT NULL, \"DeliveredByHouseMemberId\" integer NULL, \"DeliveredAt\" timestamp with time zone NULL, \"CreatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"UpdatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"IsActive\" boolean NOT NULL DEFAULT true, CONSTRAINT \"PK_BingoOrderItems\" PRIMARY KEY (\"Id\"), CONSTRAINT \"FK_BingoOrderItems_BingoMenuItems_MenuItemId\" FOREIGN KEY (\"MenuItemId\") REFERENCES batuara.\"BingoMenuItems\" (\"Id\") ON DELETE RESTRICT, CONSTRAINT \"FK_BingoOrderItems_BingoTabs_TabId\" FOREIGN KEY (\"TabId\") REFERENCES batuara.\"BingoTabs\" (\"Id\") ON DELETE CASCADE); CREATE UNIQUE INDEX IF NOT EXISTS \"IX_BingoEvents_SingleOpen\" ON batuara.\"BingoEvents\" (\"Status\") WHERE \"Status\" = 'Open'; CREATE INDEX IF NOT EXISTS \"IX_BingoMenuItems_EventId_SortOrder\" ON batuara.\"BingoMenuItems\" (\"EventId\", \"SortOrder\"); CREATE INDEX IF NOT EXISTS \"IX_BingoOrderItems_MenuItemId\" ON batuara.\"BingoOrderItems\" (\"MenuItemId\"); CREATE INDEX IF NOT EXISTS \"IX_BingoOrderItems_Status\" ON batuara.\"BingoOrderItems\" (\"Status\"); CREATE INDEX IF NOT EXISTS \"IX_BingoOrderItems_TabId\" ON batuara.\"BingoOrderItems\" (\"TabId\"); CREATE UNIQUE INDEX IF NOT EXISTS \"IX_BingoTables_EventId_Number\" ON batuara.\"BingoTables\" (\"EventId\", \"Number\"); CREATE INDEX IF NOT EXISTS \"IX_BingoTabs_EventId_Status\" ON batuara.\"BingoTabs\" (\"EventId\", \"Status\"); CREATE INDEX IF NOT EXISTS \"IX_BingoTabs_Phone\" ON batuara.\"BingoTabs\" (\"Phone\"); CREATE UNIQUE INDEX IF NOT EXISTS \"IX_BingoWaiters_EventId_HouseMemberId\" ON batuara.\"BingoWaiters\" (\"EventId\", \"HouseMemberId\"); CREATE INDEX IF NOT EXISTS \"IX_BingoWaiters_HouseMemberId\" ON batuara.\"BingoWaiters\" (\"HouseMemberId\"); INSERT INTO batuara.\"BingoEvents\" (\"Id\", \"Name\", \"EventDate\", \"Status\", \"IsTest\", \"CloseAllRequested\") VALUES (1, 'Bingo 07/11/2026', '2026-11-07T00:00:00Z', 'Draft', false, false), (2, 'Teste', '2026-11-01T00:00:00Z', 'Draft', true, false) ON CONFLICT DO NOTHING; INSERT INTO batuara.\"BingoMenuItems\" (\"Id\", \"EventId\", \"Name\", \"UnitPrice\", \"IsAvailable\", \"SortOrder\") SELECT (ev.e - 1) * 16 + m.ord, ev.e, m.name, m.price, true, m.ord FROM (VALUES (1, 'Água', 5.00), (2, 'Cachorro-quente', 10.00), (3, 'Cartela avulsa', 7.00), (4, 'Cartelas para todas rodadas - qtd. 10', 50.00), (5, 'Cerveja Heineken', 7.00), (6, 'Cervejas diversas', 5.00), (7, 'Churrasco de carne', 12.00), (8, 'Churrasco de frango', 10.00), (9, 'Churrasco de linguiça', 10.00), (10, 'Fatia de bolo', 5.00), (11, 'Fatia de cuscuz paulista', 5.00), (12, 'Mousse de chocolate', 5.00), (13, 'Porção de batata frita', 15.00), (14, 'Porção de calabresa acebolada', 15.00), (15, 'Refrigerante', 8.00), (16, 'Salada', 7.00)) AS m(ord, name, price) CROSS JOIN (VALUES (1), (2)) AS ev(e) ON CONFLICT DO NOTHING; INSERT INTO batuara.\"BingoTables\" (\"Id\", \"EventId\", \"Number\") SELECT (ev.e - 1) * 30 + n.n, ev.e, n.n FROM generate_series(1, 30) AS n(n) CROSS JOIN (VALUES (1), (2)) AS ev(e) ON CONFLICT DO NOTHING; SELECT setval(pg_get_serial_sequence('batuara.\"BingoEvents\"', 'Id'), (SELECT MAX(\"Id\") FROM batuara.\"BingoEvents\")); SELECT setval(pg_get_serial_sequence('batuara.\"BingoMenuItems\"', 'Id'), (SELECT MAX(\"Id\") FROM batuara.\"BingoMenuItems\")); SELECT setval(pg_get_serial_sequence('batuara.\"BingoTables\"', 'Id'), (SELECT MAX(\"Id\") FROM batuara.\"BingoTables\"));"

apply_migration "20261107072248_AddBingoItemRetrieval" \
    "ALTER TABLE batuara.\"BingoOrderItems\" ADD COLUMN IF NOT EXISTS \"RetrievedAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"BingoOrderItems\" ADD COLUMN IF NOT EXISTS \"RetrievedByHouseMemberId\" integer NULL;"

apply_migration "20261107073455_AddBingoPhoneVerification" \
    "ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"PhoneVerifiedAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"VerificationCodeHash\" character varying(200) NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"VerificationCodeExpiresAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"VerificationAttempts\" integer NOT NULL DEFAULT 0; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"CodeMessageId\" character varying(200) NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"CodeDeliveryStatus\" character varying(20) NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"CodeDeliveryError\" character varying(200) NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"CodeLastSentAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"CodeWindowStartedAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"CodeSendCount\" integer NOT NULL DEFAULT 0; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"ReminderSentAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"ReminderMessageId\" character varying(200) NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"ReminderDeliveryStatus\" character varying(20) NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"ReminderDeliveryError\" character varying(200) NULL; CREATE INDEX IF NOT EXISTS \"IX_BingoTabs_CodeMessageId\" ON batuara.\"BingoTabs\" (\"CodeMessageId\"); CREATE INDEX IF NOT EXISTS \"IX_BingoTabs_ReminderMessageId\" ON batuara.\"BingoTabs\" (\"ReminderMessageId\");"

apply_migration "20261107082947_AddBingoContestationAndPaymentMethods" \
    "ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"PaymentMethodId\" integer NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"PaymentMethodName\" character varying(60) NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"PaidByName\" character varying(150) NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"PaidNote\" character varying(200) NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"AmountPaid\" numeric(10,2) NULL; ALTER TABLE batuara.\"BingoOrderItems\" ADD COLUMN IF NOT EXISTS \"DeliveredByName\" character varying(150) NULL; ALTER TABLE batuara.\"BingoOrderItems\" ADD COLUMN IF NOT EXISTS \"ContestedAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"BingoOrderItems\" ADD COLUMN IF NOT EXISTS \"ContestNote\" character varying(200) NULL; ALTER TABLE batuara.\"BingoOrderItems\" ADD COLUMN IF NOT EXISTS \"CancelledAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"BingoOrderItems\" ADD COLUMN IF NOT EXISTS \"CancelledByName\" character varying(150) NULL; ALTER TABLE batuara.\"BingoOrderItems\" ADD COLUMN IF NOT EXISTS \"CancelReason\" character varying(200) NULL; ALTER TABLE batuara.\"BingoOrderItems\" ADD COLUMN IF NOT EXISTS \"ResolvedAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"BingoOrderItems\" ADD COLUMN IF NOT EXISTS \"ResolvedByName\" character varying(150) NULL; CREATE TABLE IF NOT EXISTS batuara.\"BingoPaymentMethods\" (\"Id\" integer GENERATED BY DEFAULT AS IDENTITY, \"Name\" character varying(60) NOT NULL, \"SortOrder\" integer NOT NULL, \"CreatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"UpdatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"IsActive\" boolean NOT NULL DEFAULT true, CONSTRAINT \"PK_BingoPaymentMethods\" PRIMARY KEY (\"Id\")); CREATE UNIQUE INDEX IF NOT EXISTS \"IX_BingoPaymentMethods_Name_Lower\" ON batuara.\"BingoPaymentMethods\" (lower(\"Name\")); INSERT INTO batuara.\"BingoPaymentMethods\" (\"Name\", \"SortOrder\") VALUES ('Dinheiro', 1), ('Pix', 2), ('Cartão de crédito', 3), ('Cartão de débito', 4) ON CONFLICT DO NOTHING; UPDATE batuara.\"BingoOrderItems\" i SET \"DeliveredByName\" = hm.\"FullName\" FROM batuara.\"HouseMembers\" hm WHERE i.\"DeliveredByName\" IS NULL AND i.\"DeliveredByHouseMemberId\" = hm.\"Id\"; UPDATE batuara.\"BingoTabs\" t SET \"AmountPaid\" = COALESCE((SELECT SUM(i.\"UnitPrice\" * i.\"Quantity\") FROM batuara.\"BingoOrderItems\" i WHERE i.\"TabId\" = t.\"Id\" AND i.\"Status\" <> 'Cancelled'), 0) WHERE t.\"Status\" = 'Paid' AND t.\"AmountPaid\" IS NULL;"

apply_migration "20261107155915_AddBingoExitCheck" \
    "ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"ExitCheckedAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"ExitCheckedByName\" character varying(150) NULL;"

apply_migration "20261107182149_MakeHouseMemberBirthDateOptional" \
    "ALTER TABLE batuara.\"HouseMembers\" ALTER COLUMN \"BirthDate\" DROP NOT NULL;"

apply_migration "20261107214322_AddBingoPhotoTabs" \
    "CREATE TABLE IF NOT EXISTS batuara.\"BingoPhotoTabs\" (\"Id\" integer GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, \"EventId\" integer NOT NULL REFERENCES batuara.\"BingoEvents\"(\"Id\") ON DELETE RESTRICT, \"Label\" character varying(60) NOT NULL, \"ItemsJson\" text NOT NULL, \"Total\" numeric(10,2) NOT NULL, \"Photo\" bytea NOT NULL, \"CreatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"UpdatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"IsActive\" boolean NOT NULL DEFAULT true); CREATE INDEX IF NOT EXISTS \"IX_BingoPhotoTabs_EventId\" ON batuara.\"BingoPhotoTabs\" (\"EventId\");"

apply_migration "20261108184052_AddBingoPhotoTabComandaNumber" \
    "ALTER TABLE batuara.\"BingoPhotoTabs\" ADD COLUMN IF NOT EXISTS \"ComandaNumber\" character varying(10) NULL; UPDATE batuara.\"BingoPhotoTabs\" SET \"ComandaNumber\" = NULLIF(LTRIM(substring(\"Label\" from 'Comanda ([0-9]+)'), '0'), '') WHERE \"ComandaNumber\" IS NULL AND \"Label\" ~ 'Comanda [0-9]+';"

apply_migration "20261108214923_AddBingoPhotoTabCancel" \
    "ALTER TABLE batuara.\"BingoPhotoTabs\" ADD COLUMN IF NOT EXISTS \"CancelledAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"BingoPhotoTabs\" ADD COLUMN IF NOT EXISTS \"CancelReason\" character varying(200) NULL; ALTER TABLE batuara.\"BingoPhotoTabs\" ADD COLUMN IF NOT EXISTS \"CancelledByName\" character varying(150) NULL;"

apply_migration "20261109045803_AddBingoPhotoTabPaymentMethod" \
    "ALTER TABLE batuara.\"BingoPhotoTabs\" ADD COLUMN IF NOT EXISTS \"PaymentMethod\" character varying(60) NULL;"

apply_migration "20261110021005_AddBingoSplitPayments" \
    "ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"PaymentsJson\" text NULL; ALTER TABLE batuara.\"BingoPhotoTabs\" ADD COLUMN IF NOT EXISTS \"PaymentsJson\" text NULL;"

apply_migration "20261113014956_AddBingoTableSeating" \
    "ALTER TABLE batuara.\"BingoTables\" ADD COLUMN IF NOT EXISTS \"Capacity\" integer NOT NULL DEFAULT 4; ALTER TABLE batuara.\"BingoTables\" ADD COLUMN IF NOT EXISTS \"IsExclusive\" boolean NOT NULL DEFAULT false; ALTER TABLE batuara.\"BingoTabs\" ADD COLUMN IF NOT EXISTS \"PartySize\" integer NOT NULL DEFAULT 1;"

apply_migration "20261124192357_AddMemberBroadcastOptIn" \
    "ALTER TABLE batuara.\"HouseMembers\" ADD COLUMN IF NOT EXISTS \"WhatsAppOptIn\" boolean NOT NULL DEFAULT false; ALTER TABLE batuara.\"HouseMembers\" ADD COLUMN IF NOT EXISTS \"WhatsAppOptInAt\" timestamp with time zone NULL; ALTER TABLE batuara.\"HouseMembers\" ADD COLUMN IF NOT EXISTS \"WhatsAppOptInSource\" character varying(200) NULL; CREATE TABLE IF NOT EXISTS batuara.\"MemberBroadcastDeliveries\" (\"Id\" integer GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, \"Campaign\" character varying(60) NOT NULL, \"HouseMemberId\" integer NOT NULL, \"PhoneE164\" character varying(20) NOT NULL, \"TemplateName\" character varying(80) NOT NULL, \"Status\" character varying(20) NOT NULL, \"WhatsAppMessageId\" character varying(100) NULL, \"Error\" character varying(500) NULL, \"SentAt\" timestamp with time zone NULL, \"CreatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"UpdatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"IsActive\" boolean NOT NULL DEFAULT true); CREATE UNIQUE INDEX IF NOT EXISTS \"IX_MemberBroadcastDeliveries_Campaign_HouseMemberId\" ON batuara.\"MemberBroadcastDeliveries\" (\"Campaign\", \"HouseMemberId\") WHERE \"Status\" = 'Sent';"

apply_migration "20261125022806_AddActivityLogs" \
    "CREATE TABLE IF NOT EXISTS batuara.\"ActivityLogs\" (\"Id\" integer GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, \"UserName\" character varying(200) NOT NULL, \"UserId\" character varying(100) NULL, \"Action\" character varying(200) NOT NULL, \"EntityType\" character varying(100) NOT NULL, \"EntityId\" character varying(100) NULL, \"Details\" character varying(1000) NULL, \"CreatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"UpdatedAt\" timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP, \"IsActive\" boolean NOT NULL DEFAULT true); CREATE INDEX IF NOT EXISTS \"IX_ActivityLogs_CreatedAt\" ON batuara.\"ActivityLogs\" (\"CreatedAt\");"

apply_migration "20261212043146_AddWhatsAppMessageDeliveryStatus" \
    "ALTER TABLE batuara.\"WhatsAppMessages\" ADD COLUMN IF NOT EXISTS \"DeliveryError\" character varying(200) NULL; ALTER TABLE batuara.\"WhatsAppMessages\" ADD COLUMN IF NOT EXISTS \"DeliveryStatus\" character varying(20) NULL; ALTER TABLE batuara.\"WhatsAppMessages\" ADD COLUMN IF NOT EXISTS \"DeliveryUpdatedAt\" timestamp with time zone NULL;"

# --- Guarda de drift: toda migration do codigo precisa estar no historico do banco ---
# Impede que uma migration nova seja esquecida nesta lista (o app nao migra no startup:
# DB_APPLY_MIGRATIONS_ON_STARTUP=false) e o deploy siga com schema defasado.
MIGRATIONS_DIR="src/Backend/Batuara.Infrastructure/Data/Migrations"
APPLIED_IDS=$(docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -tAc \
    "SELECT \"MigrationId\" FROM batuara.\"__EFMigrationsHistory\";") \
    || migration_failed "(verificacao)" "nao foi possivel ler o historico de migrations"
MISSING=""
for f in "$MIGRATIONS_DIR"/*.cs; do
    base=$(basename "$f" .cs)
    case "$base" in *.Designer|*Snapshot) continue ;; esac
    echo "$APPLIED_IDS" | grep -qx "$base" || MISSING="$MISSING $base"
done
if [ -n "$MISSING" ]; then
    migration_failed "(drift)" "migrations no codigo sem registro no banco e sem apply_migration neste script:$MISSING"
fi
log_success "Todas as migrations do codigo constam no historico do banco"

log_success "Database migrations complete"

# --- Step 4: Rolling update - API first ---
DEPLOY_STATE="api"
log_info "Step 4: Rebuilding and restarting API (rolling)..."

API_CONTAINER="${COMPOSE_PROJECT_NAME:-batuara-net}-api"
$COMPOSE_CMD --env-file .env.production -f "$COMPOSE_FILE" up -d --build --no-deps --force-recreate api

if ! wait_for_healthy "$API_CONTAINER" "http://localhost:${API_PORT:-3003}/health" $HEALTH_TIMEOUT; then
    log_error "API failed health check!"
    rollback
fi

# --- Step 5: Rolling update - Public Website ---
DEPLOY_STATE="publicwebsite"
log_info "Step 5: Rebuilding and restarting Public Website (rolling)..."

PUBLIC_CONTAINER="${COMPOSE_PROJECT_NAME:-batuara-net}-public-website"
$COMPOSE_CMD --env-file .env.production -f "$COMPOSE_FILE" up -d --build --no-deps --force-recreate publicwebsite

if ! wait_for_healthy "$PUBLIC_CONTAINER" "http://localhost:3000" 90; then
    log_warning "Public Website health check uncertain - container may still be starting"
fi

# --- Step 6: Rolling update - Admin Dashboard ---
DEPLOY_STATE="admindashboard"
log_info "Step 6: Rebuilding and restarting Admin Dashboard (rolling)..."

ADMIN_CONTAINER="${COMPOSE_PROJECT_NAME:-batuara-net}-admin-dashboard"
$COMPOSE_CMD --env-file .env.production -f "$COMPOSE_FILE" up -d --build --no-deps --force-recreate admindashboard

if ! wait_for_healthy "$ADMIN_CONTAINER" "http://localhost:3001" 90; then
    log_warning "Admin Dashboard health check uncertain - container may still be starting"
fi

log_info "Removing obsolete Batuara containers (no DB changes)..."
$COMPOSE_CMD --env-file .env.production -f "$COMPOSE_FILE" up -d --no-deps --remove-orphans api publicwebsite admindashboard > /dev/null 2>&1 || true

log_info "Cleaning up stopped Batuara containers only..."
STOPPED_CONTAINERS=$(docker ps -a -q --filter "status=exited" --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME:-batuara-net}" || true)
if [ -n "${STOPPED_CONTAINERS}" ]; then
    docker rm ${STOPPED_CONTAINERS} > /dev/null 2>&1 || true
fi

# --- Step 7: Connect nginx-proxy to application network ---
DEPLOY_STATE="nginx"
log_info "Step 7: Connecting nginx-proxy to application network..."

DOCKER_NETWORK_NAME="${COMPOSE_PROJECT_NAME:-batuara-net}_${DOCKER_NETWORK:-batuara-network}"
NGINX_CONTAINER="nginx-proxy"

if docker ps --format '{{.Names}}' | grep -q "^${NGINX_CONTAINER}$"; then
    # Connect nginx-proxy to the application network (ignore error if already connected)
    if docker network connect "$DOCKER_NETWORK_NAME" "$NGINX_CONTAINER" 2>/dev/null; then
        log_success "nginx-proxy connected to $DOCKER_NETWORK_NAME"
    else
        log_info "nginx-proxy already connected to $DOCKER_NETWORK_NAME"
    fi

    # Graceful reload to re-resolve container DNS without dropping connections
    # Using nginx -s reload instead of docker restart to avoid:
    # 1. Downtime for other projects (MobileMed, etc.) sharing nginx-proxy
    # 2. Risk of losing dynamically-added network connections
    log_info "Reloading nginx-proxy to refresh container name resolution..."
    if docker exec "$NGINX_CONTAINER" nginx -t > /dev/null 2>&1; then
        docker exec "$NGINX_CONTAINER" nginx -s reload > /dev/null 2>&1 || true
        sleep 2
        log_success "nginx-proxy reloaded successfully"
    else
        log_warning "nginx-proxy configuration test failed - check /var/www/nginx/nginx.conf"
    fi

    # Verify nginx-proxy is still connected to the application network after reload
    if docker network inspect "$DOCKER_NETWORK_NAME" --format '{{range .Containers}}{{.Name}} {{end}}' 2>/dev/null | grep -q "$NGINX_CONTAINER"; then
        log_success "nginx-proxy confirmed on $DOCKER_NETWORK_NAME"
    else
        log_warning "nginx-proxy not found on $DOCKER_NETWORK_NAME - attempting reconnect"
        docker network connect "$DOCKER_NETWORK_NAME" "$NGINX_CONTAINER" 2>/dev/null || true
    fi
else
    log_warning "nginx-proxy container not found - skipping network connection"
    log_warning "If using nginx-proxy, connect it manually: docker network connect $DOCKER_NETWORK_NAME $NGINX_CONTAINER"
fi

# --- Step 8: Final verification ---
DEPLOY_STATE="verify"
log_info "Step 8: Final verification..."

echo ""
echo "=== Container Status ==="
docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' | grep -i batuara || echo "No batuara containers found"

echo ""
echo "=== Health Checks ==="
check_endpoint() {
    local url=$1
    local name=$2
    if curl -sf --max-time 5 "$url" > /dev/null 2>&1; then
        log_success "$name: OK"
    else
        log_warning "$name: Not responding (may need more time)"
    fi
}
check_endpoint "http://localhost:${API_PORT:-3003}/health" "API"
check_endpoint "http://localhost:${PUBLIC_WEBSITE_PORT:-3000}" "PublicWebsite"
check_endpoint "http://localhost:${ADMIN_DASHBOARD_PORT:-3001}" "AdminDashboard"

# Check nginx-proxy routes if nginx-proxy is running
if docker ps --format '{{.Names}}' | grep -q "^${NGINX_CONTAINER}$"; then
    echo ""
    echo "=== Nginx Proxy Routes ==="
    check_endpoint "http://localhost/batuara-api/health" "Nginx → API"
    check_endpoint "http://localhost/batuara-public/" "Nginx → PublicWebsite"
    check_endpoint "http://localhost/batuara-admin/" "Nginx → AdminDashboard"
fi

# --- Cleanup ---
if [ "${ENABLE_GLOBAL_PRUNE:-false}" = "true" ]; then
    log_warning "ENABLE_GLOBAL_PRUNE=true - running global Docker prune commands"
    docker container prune -f > /dev/null 2>&1 || true
    docker image prune -f > /dev/null 2>&1 || true
fi

echo ""
echo "============================================="
log_success "Deployment completed successfully!"
echo "  Commit: ${GITHUB_SHA:0:8}"
echo "  Time: $(date)"
echo "============================================="
