#!/bin/bash
# snapshot_pg_stat_activity_v2.sh
# Снимает снапшоты pg_stat_activity каждые 15 секунд.
# Работает в паре узел1/узел2 без Patroni. Сам находит primary и пишет в него.
# При переключении (failover) автоматически переходит на новый primary.

set -u

# ---------- Настройки (можно переопределить через окружение) ----------
# Параметры первого узла
NODE1_HOST="${NODE1_HOST:-localhost}"
NODE1_PORT="${NODE1_PORT:-5432}"
NODE1_USER="${NODE1_USER:-postgres}"
NODE1_DB="${NODE1_DB:-postgres}"

# Параметры второго узла
NODE2_HOST="${NODE2_HOST:-localhost}"
NODE2_PORT="${NODE2_PORT:-5432}"
NODE2_USER="${NODE2_USER:-postgres}"
NODE2_DB="${NODE2_DB:-postgres}"

# Общие настройки
INTERVAL="${INTERVAL:-15}"                 # интервал между снапшотами (сек)
MAX_ERRORS="${MAX_ERRORS:-5}"              # допустимое число последовательных ошибок
LOG_FILE="${LOG_FILE:-/var/log/pg_stat_snapshots_v2.log}"
HIST_TABLE="public.pg_stat_activity_history"
# ---------------------------------------------------------------------

log_msg() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S %Z')] $*" | tee -a "$LOG_FILE"
}

# Утилита выполнения запроса на заданном узле
run_sql() {
    local host=$1 port=$2 user=$3 db=$4 sql=$5
    psql -h "$host" -p "$port" -U "$user" -d "$db" \
         -At --no-psqlrc -c "$sql" 2>&1
}

# Проверка, является ли узел primary (0 – да, 1 – нет, 2 – ошибка соединения)
is_primary() {
    local host=$1 port=$2 user=$3 db=$4
    local res
    res=$(run_sql "$host" "$port" "$user" "$db" "SELECT pg_is_in_recovery();" 2>/dev/null)
    local rc=$?
    if [ $rc -ne 0 ]; then
        return 2
    fi
    if [ "$res" = "f" ]; then
        return 0
    else
        return 1
    fi
}

# Создать таблицу снапшотов на указанном узле
create_table() {
    local host=$1 port=$2 user=$3 db=$4
    log_msg "Создание таблицы $HIST_TABLE на ${host}:${port}..."
    local sql="CREATE TABLE IF NOT EXISTS ${HIST_TABLE} (
        snapshot_time timestamptz NOT NULL DEFAULT now(),
        LIKE pg_stat_activity
    );"
    local idx="CREATE INDEX IF NOT EXISTS idx_hist_snap_time
               ON ${HIST_TABLE} (snapshot_time);"

    local out
    out=$(run_sql "$host" "$port" "$user" "$db" "$sql")
    if [ $? -ne 0 ]; then
        log_msg "ERROR: не удалось создать таблицу: $out"
        return 1
    fi
    out=$(run_sql "$host" "$port" "$user" "$db" "$idx")
    if [ $? -ne 0 ]; then
        log_msg "WARNING: не удалось создать индекс: $out"
    fi
    log_msg "Таблица готова."
    return 0
}

# Вставка снапшота на указанном узле
take_snapshot() {
    local host=$1 port=$2 user=$3 db=$4
    local sql="INSERT INTO ${HIST_TABLE} SELECT now(), * FROM pg_stat_activity;"
    local out
    out=$(run_sql "$host" "$port" "$user" "$db" "$sql")
    local rc=$?
    if [ $rc -ne 0 ]; then
        # Если ошибка из-за read-only, это можно использовать для переключения
        if echo "$out" | grep -qi "read-only"; then
            log_msg "Узел ${host}:${port} только для чтения (standby)"
            return 2    # специальный код для read-only
        fi
        log_msg "ERROR: ошибка вставки: $out"
        return 1
    fi
    log_msg "Снапшот сохранён на ${host}:${port}"
    return 0
}

# ---------- Основной блок ----------
log_msg "Запуск снапшотов pg_stat_activity (интервал=${INTERVAL}s)."
log_msg "Узлы: узел1=${NODE1_HOST}:${NODE1_PORT}, узел2=${NODE2_HOST}:${NODE2_PORT}"

# Определяем текущий primary при старте
ACTIVE_HOST="" ACTIVE_PORT="" ACTIVE_USER="" ACTIVE_DB=""
for node in 1 2; do
    if [ "$node" -eq 1 ]; then
        h="$NODE1_HOST"; p="$NODE1_PORT"; u="$NODE1_USER"; d="$NODE1_DB"
    else
        h="$NODE2_HOST"; p="$NODE2_PORT"; u="$NODE2_USER"; d="$NODE2_DB"
    fi
    is_primary "$h" "$p" "$u" "$d"
    rc=$?
    if [ $rc -eq 0 ]; then
        ACTIVE_HOST="$h"; ACTIVE_PORT="$p"; ACTIVE_USER="$u"; ACTIVE_DB="$d"
        log_msg "Найден primary: ${h}:${port}"
        break
    elif [ $rc -eq 2 ]; then
        log_msg "Предупреждение: нет соединения с ${h}:${p}"
    fi
done

if [ -z "$ACTIVE_HOST" ]; then
    log_msg "ERROR: не удалось найти primary среди узлов. Выход."
    exit 1
fi

# Создаём таблицу на текущем primary
create_table "$ACTIVE_HOST" "$ACTIVE_PORT" "$ACTIVE_USER" "$ACTIVE_DB" || exit 1

# Обработка сигналов для корректного завершения
trap 'log_msg "Получен сигнал завершения, выхожу."; exit 0' SIGINT SIGTERM

error_count=0
while true; do
    take_snapshot "$ACTIVE_HOST" "$ACTIVE_PORT" "$ACTIVE_USER" "$ACTIVE_DB"
    snap_rc=$?

    if [ $snap_rc -eq 0 ]; then
        error_count=0
    else
        # Возможно, primary изменился — ищем новый
        log_msg "Попытка найти новый primary..."
        NEW_HOST="" NEW_PORT="" NEW_USER="" NEW_DB=""
        for node in 1 2; do
            if [ "$node" -eq 1 ]; then
                h="$NODE1_HOST"; p="$NODE1_PORT"; u="$NODE1_USER"; d="$NODE1_DB"
            else
                h="$NODE2_HOST"; p="$NODE2_PORT"; u="$NODE2_USER"; d="$NODE2_DB"
            fi
            # Пропускаем текущий активный (можно и не пропускать)
            if [ "$h" = "$ACTIVE_HOST" ] && [ "$p" = "$ACTIVE_PORT" ]; then
                continue
            fi
            is_primary "$h" "$p" "$u" "$d"
            if [ $? -eq 0 ]; then
                NEW_HOST="$h"; NEW_PORT="$p"; NEW_USER="$u"; NEW_DB="$d"
                break
            fi
        done

        if [ -n "$NEW_HOST" ]; then
            log_msg "Переключение на новый primary: ${NEW_HOST}:${NEW_PORT}"
            ACTIVE_HOST="$NEW_HOST"; ACTIVE_PORT="$NEW_PORT"
            ACTIVE_USER="$NEW_USER"; ACTIVE_DB="$NEW_DB"
            # Гарантируем наличие таблицы на новом primary
            if ! create_table "$ACTIVE_HOST" "$ACTIVE_PORT" "$ACTIVE_USER" "$ACTIVE_DB"; then
                ((error_count++))
                log_msg "Ошибка создания таблицы на новом primary (ошибок: ${error_count})"
            else
                error_count=0
            fi
        else
            ((error_count++))
            log_msg "Новый primary не найден (ошибок подряд: ${error_count})"
        fi

        if [ $error_count -ge "$MAX_ERRORS" ]; then
            log_msg "Превышен лимит ошибок, завершаю работу."
            exit 1
        fi
    fi

    sleep "$INTERVAL"
done
