#!/bin/bash
# Astra PrintFix — CUPS / Windows / Linux. Запуск: sudo bash printer.sh
set -euo pipefail
export LC_ALL=C
if [[ -S /run/cups/cups.sock ]]; then
  export CUPS_SERVER=/run/cups/cups.sock
else
  export CUPS_SERVER=localhost
fi
warn(){ printf "[!] %s\n" "$*" >&2; }
ok(){ printf "[OK] %s\n" "$*"; }
info(){ printf "[ИНФО] %s\n" "$*"; }
need(){ command -v "$1" >/dev/null || { warn "Не найдено: $1. Используйте утверждённые пакеты Astra."; return 1; }; }
choose(){ local x; if (($# == 1)); then printf "Выбран единственный принтер: %s\n" "$1" >&2; printf "%s\n" "$1"; return 0; fi; local PS3="Введите номер (0 — отмена): "; select x in "$@"; do [[ $REPLY == 0 ]] && return 1; if [[ -n "$x" ]]; then printf "%s\n" "$x"; return 0; fi; warn "Введите номер из списка."; done; return 1; }
queues(){ lpstat -p | awk '$1=="printer"{print $2}'; }
pick(){ local -a q; mapfile -t q < <(queues); ((${#q[@]})) || { warn "Нет очередей"; return 1; }; choose "${q[@]}"; }
valid_queue(){ [[ $1 =~ ^[A-Za-z0-9_.-]+$ ]]; }
backup(){ local d; d=$(mktemp -d /var/backups/astraprintfix.XXXXXXXX) || return 1; cp -a /etc/cups "$d/" || return 1; ok "Резервная копия: $d"; }
policy(){ valid_queue "$1" && lpadmin -p "$1" -o printer-error-policy=retry-job; }
diagnose(){
  local rc=0
  systemctl is-active cups || rc=1
  lpstat -r -p -a || rc=1
  lpstat -o || rc=1
  command -v lsusb >/dev/null && lsusb || true
  lpinfo -m 2>/dev/null | grep -Ei "HP|Brother|Pantum|Samsung|SpliX" | head -n 40 || true
  journalctl -u cups -n 30 --no-pager || true
  echo "IPP: порт 631; SMB: порт 445 (если уже разрешён и настроен)."
  command -v ss >/dev/null && ss -ltn | grep -E ":(631|445|9100)[[:space:]]" || true
  return "$rc"
}
share(){
  local p a; p=$(pick) || return 1; valid_queue "$p" || return 1
  echo "Публикация только в заранее разрешённом сегменте. Проверьте конфигурацию CUPS и сетевые ACL с администратором."
  read -rp "Разрешение подтверждено и ограничения уже настроены? (да/нет): " a || return 1
  [[ $a == yes || $a == да || $a == д ]] || { warn "Операция отменена."; return 1; }
  backup || return 1
  lpadmin -p "$p" -o printer-is-shared=true || return 1
  policy "$p" || return 1
  echo "Если глобальная публикация CUPS выключена, администратор должен включить её в утверждённой конфигурации."
  echo "Windows: http://<разрешённый-IP-Astra>:631/printers/$p"
  echo "Linux: ipp://<разрешённый-IP-Astra>:631/printers/$p"
  echo "Windows 7 Embedded: при отсутствии IPP используйте утверждённый SMB-сервер печати и совместимый драйвер."
  echo "IP: $(hostname -I)"
  echo "Скрипт не открывает межсетевой экран и не создаёт неаутентифицированный порт 9100."
}
install_queue(){
  local p=$1 uri=$2 model d; valid_queue "$p" || { warn "Недопустимое имя очереди"; return 1; }
  local -a options=(-p "$p" -E -v "$uri" -o printer-is-shared=false -o printer-error-policy=retry-job)
  if [[ $uri == smb://* ]]; then
    options+=(-o auth-info-required=username,password)
  fi
  if lpstat -p "$p" >/dev/null 2>&1; then warn "Очередь уже существует; не перезаписываю."; return 1; fi
  backup || return 1
  if [[ $uri == ipp://* ]] && lpadmin "${options[@]}" -m everywhere 2>/dev/null; then :
  else
    read -rp "Модель для поиска установленного драйвера: " model || return 1
    [[ -n $model ]] || return 1
    local -a drivers; mapfile -t drivers < <(lpinfo -m | grep -iF -- "$model" || true)
    ((${#drivers[@]})) || { warn "Подходящего локального драйвера нет. Установите утверждённый пакет производителя."; return 1; }
    d=$(choose "${drivers[@]}") || return 1
    lpadmin "${options[@]}" -m "${d%% *}" || return 1
  fi
  ok "Очередь $p создана"
}
smb_backend_available(){ [[ -x /usr/lib/cups/backend/smb ]]; }
connect_windows(){
  local host p s domain user uri current
  read -rp "Разрешённый сервер Windows (IP или DNS): " host || return 1
  read -rp "Сетевое имя принтера: " s || return 1
  read -rp "Локальное имя очереди: " p || return 1
  [[ $host =~ ^[A-Za-z0-9.-]+$ && $s =~ ^[A-Za-z0-9_.-]+$ ]] && valid_queue "$p" || { warn "Недопустимый адрес или имя."; return 1; }
  smb_backend_available || { warn "Не найден SMB-модуль CUPS. Проверьте согласованный пакет smbclient."; return 1; }
  need smbclient || return 1
  read -rp "Имя компьютера Windows или домен (для локальной учётной записи — hostname Windows): " domain || return 1
  read -rp "Пользователь Windows: " user || return 1
  [[ $domain =~ ^[A-Za-z0-9_.-]+$ && $user =~ ^[A-Za-z0-9_.-]+$ ]] || { warn "Недопустимое имя пользователя или домена."; return 1; }
  info "Проверка доступа к указанному принтеру. Введите пароль в запросе smbclient."
  if ! smbclient "//$host/$s" -U "$domain/$user" -c 'queue'; then
    warn "Проверка SMB не пройдена. Очередь CUPS не изменена. Проверьте пароль, домен и разрешение печати."
    return 1
  fi
  ok "Доступ к ресурсу SMB подтверждён."
  uri="smb://$domain/$host/$s"
  if lpstat -p "$p" >/dev/null 2>&1; then
    current=$(lpstat -v "$p") || return 1
    [[ $current == *"smb://$host/$s" || $current == *"$uri" ]] || { warn "Имя уже занято другой очередью. Выберите другое имя."; return 1; }
    confirm_ru "Обновить аутентификацию существующей очереди, сохранив драйвер?" || return 1
    backup || return 1
    lpadmin -p "$p" -v "$uri" -o auth-info-required=username,password || return 1
  else
    install_queue "$p" "$uri" || return 1
  fi
  info "Очередь настроена, физическая печать ещё не проверена."
  printf 'В мониторе печати используйте пользователя %s (домен уже указан в адресе принтера).\n' "$user"
  echo "Если рабочий стол поддерживает защищённое запоминание пароля, используйте его согласно политике организации."
  echo "Без такой интеграции CUPS может запрашивать пароль повторно. Скрипт не сохраняет пароль открытым текстом."
  echo "Если задание остановлено, проверьте журнал CUPS и наличие необходимого плагина драйвера."
}
connect_linux(){
  local host p q; read -rp "Разрешённый сервер Linux (IP или DNS): " host || return 1
  read -rp "Имя удалённой очереди: " q || return 1
  read -rp "Локальное имя очереди: " p || return 1
  [[ $host =~ ^[A-Za-z0-9.-]+$ ]] && valid_queue "$q" || return 1
  install_queue "$p" "ipp://$host:631/printers/$q"
}
configure(){
  local p
  p=$(pick) || return 1
  configure_for_queue "$p"
}
configure_for_queue(){
  local p=$1
  backup || return 1
  policy "$p" || return 1
  ok "Политика retry-job настроена. Возможны повторно напечатанные страницы."
  echo "При замятии, отсутствии бумаги или тонера устраните физическую причину; CUPS повторит задание, если драйвер поддерживает это."
}
watch_once(){
  local status
  if ! systemctl is-active --quiet cups; then
    logger -t astraprintfix "Служба CUPS остановлена. Запрашиваю запуск."
    systemctl start cups && systemctl is-active --quiet cups || return 1
    logger -t astraprintfix "[ИСПРАВЛЕНО] Служба CUPS снова работает."
  fi
  # Не включаем вручную остановленные очереди, не отменяем задания, не перезапускаем рабочую службу.
  status=$(lpstat -p 2>&1) || { logger -t astraprintfix "Не удалось запросить список очередей CUPS."; return 1; }
  if grep -qiE "disabled|stopped" <<< "$status"; then logger -t astraprintfix "Обнаружена остановленная очередь. Проверьте lpstat -p -l."; fi
}
install_watch(){
  local target=/usr/local/sbin/astraprintfix
  if [[ $(readlink -f "$0") != "$target" ]]; then install -m 0750 "$0" "$target" || return 1; fi
  cat > /etc/systemd/system/astraprintfix.service <<'EOF' || return 1
[Unit]
Description=Astra PrintFix CUPS health check
After=cups.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/astraprintfix --watch
TimeoutStartSec=45
EOF
  cat > /etc/systemd/system/astraprintfix.timer <<'EOF' || return 1
[Unit]
Description=Periodic CUPS health check
[Timer]
OnBootSec=60s
OnUnitActiveSec=60s
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload || return 1; systemctl enable --now astraprintfix.timer || return 1
  ok "Контроль CUPS включён; journalctl -t astraprintfix"
}
confirm_ru(){ local answer; read -rp "$1 (да/нет): " answer || return 1; [[ $answer == yes || $answer == y || $answer == д || $answer == да ]]; }
os_release(){
  local version=unknown
  if [[ -r /etc/astra_version ]]; then
    read -r version < /etc/astra_version || true
    info "Версия Astra Linux по /etc/astra_version — $version."
  else
    warn "Файл /etc/astra_version отсутствует. Версия Astra Linux не подтверждена."
  fi
}

APT_STRICT=(
  -o Acquire::Retries=0
  -o Acquire::http::Timeout=15
  -o Acquire::https::Timeout=15
  -o Acquire::AllowInsecureRepositories=false
  -o Acquire::AllowWeakRepositories=false
  -o Acquire::AllowDowngradeToInsecureRepositories=false
  -o APT::Get::AllowUnauthenticated=false
  -o APT::Update::Error-Mode=any
)

samba_repo_check(){
  local candidate pkg rc=0
  for pkg in samba smbclient; do
    candidate=$(apt-cache "$@" policy "$pkg" | awk '$1 == "Candidate:" && !seen++ {print $2}') || return 1
    if [[ -z $candidate || $candidate == "(none)" ]]; then
      warn "Нет кандидата APT для пакета $pkg."
      rc=1
    else
      ok "Кандидат APT для $pkg — $candidate."
    fi
  done
  return "$rc"
}

repo_dns_check(){
  local targets line host rc=0
  local -A seen=()
  targets=$(apt-get "$@" --print-uris update) || return 1
  while IFS= read -r line; do
    if [[ $line =~ ^\'https?://([^/]+)/ ]]; then
      host=${BASH_REMATCH[1]##*@}
      # Убираем порт, сохраняя адреса IPv6 в квадратных скобках.
      if [[ $host == \[* ]]; then
        host=${host#\[}
        host=${host%%\]*}
      else
        host=${host%%:*}
      fi
      [[ $host ]] || continue
      [[ ${seen[$host]:-} ]] && continue
      seen[$host]=1
      if timeout 8 getent ahosts "$host" >/dev/null 2>&1; then
        ok "DNS разрешает $host."
      else
        warn "DNS не разрешает $host."
        rc=1
      fi
    fi
  done <<< "$targets"
  if ((${#seen[@]} == 0)); then
    info "В активных источниках APT нет сетевых адресов HTTP(S)."
  fi
  return "$rc"
}

refresh_apt(){
  if run_step "Обновление подписанных индексов APT" apt-get "${APT_STRICT[@]}" "$@" update; then
    return 0
  fi
  repo_dns_check "$@" || true
  warn "Обновление APT завершилось ошибкой. Проверьте разделы, подписи и доступность активных источников по сообщениям APT."
  return 1
}

check_samba_candidates(){
  samba_repo_check "$@" &&
    run_step "Проверка зависимостей Samba" apt-get "${APT_STRICT[@]}" "$@" -s install samba smbclient
}

samba_is_installed(){
  command -v smbd >/dev/null && command -v smbclient >/dev/null && command -v testparm >/dev/null
}

install_samba_packages(){
  confirm_ru "Установить Samba и smbclient из проверенных источников?" || return 1
  run_step "Установка пакетов Samba" apt-get "${APT_STRICT[@]}" "$@" install samba smbclient || return 1
  samba_is_installed || { warn "После установки отсутствуют smbd, smbclient или testparm."; return 1; }
}

approved_repo_install(){
  local mode=$1 source tmpdir uri_pattern
  local -a opts
  if [[ $mode == local ]]; then
    uri_pattern='file:/'
    info "Для работы без Интернета нужен утверждённый подписанный локальный APT-репозиторий с зависимостями."
  else
    uri_pattern='(https?://|file:/)'
  fi
  read -rp "Путь к утверждённому файлу .list (Enter — отмена): " source || return 1
  [[ -n $source && -f $source && -r $source && $source == *.list ]] || { warn "Файл недоступен."; return 1; }
  (
    tmpdir=$(mktemp -d "${TMPDIR:-/var/tmp}/astraprintfix-apt.XXXXXXXX") || exit 1
    trap 'rm -rf -- "$tmpdir"' EXIT
    chmod 0755 "$tmpdir" || exit 1
    mkdir -m 0755 "$tmpdir/lists" || exit 1
    install -m 0644 -- "$source" "$tmpdir/approved.list" || exit 1
    if ! awk -v uri="$uri_pattern" '
      /^[[:space:]]*(#|$)/ {next}
      $0 ~ ("^[[:space:]]*deb[[:space:]]+(\\[[^]]+\\][[:space:]]+)?" uri) {n++; next}
      {exit 1}
      END {if (!n) exit 1}
    ' "$tmpdir/approved.list"; then
      warn "Нужны активные строки deb для выбранного типа источника."
      exit 1
    fi
    if grep -Eiq '^[[:space:]]*deb[[:space:]]+\[[^]]*(trusted|allow-insecure|allow-weak|allow-downgrade-to-insecure)[[:space:]]*=[[:space:]]*(yes|true|1|on)' "$tmpdir/approved.list"; then
      warn "Источник отключает проверку подлинности APT."
      exit 1
    fi
    confirm_ru "Источник соответствует версии Astra, подписан и согласован администратором?" || exit 1
    opts=(-o "Dir::Etc::sourcelist=$tmpdir/approved.list" -o Dir::Etc::sourceparts=- -o "Dir::State::lists=$tmpdir/lists")
    refresh_apt "${opts[@]}" || exit 1
    check_samba_candidates "${opts[@]}" || exit 1
    install_samba_packages "${opts[@]}" || exit 1
  )
}

samba_packages(){
  if samba_is_installed; then
    ok "Samba и необходимые утилиты уже установлены."
    return 0
  fi
  os_release
  need apt-get || return 1
  need apt-cache || return 1
  confirm_ru "Администратор согласовал использование источников APT для этой версии Astra?" || return 1
  if refresh_apt && check_samba_candidates; then
    install_samba_packages
    return
  fi
  info "Для Astra Linux SE 1.8 проверьте основной и расширенный репозитории одного согласованного обновления."
  echo "1) Использовать утверждённый подписанный локальный репозиторий"
  echo "2) Использовать другой утверждённый файл источников .list"
  echo "0) Отмена"
  local choice
  read -rp "Выберите вариант: " choice || return 1
  case "$choice" in
    1) approved_repo_install local;;
    2) approved_repo_install approved;;
    *) warn "Установка отменена."; return 1;;
  esac
}
samba_config_valid(){ testparm -s >/dev/null; }

samba_check(){
  need testparm || return 1
  samba_config_valid || return 1
  systemctl is-active --quiet smbd || { warn "Samba не запущена."; return 1; }
  echo "Минимальный протокол:"; testparm -s --parameter-name="server min protocol" 2>/dev/null || true
  echo "Привязка интерфейсов:"; testparm -s --parameter-name="interfaces" 2>/dev/null || true
  echo "Ограничение интерфейсов:"; testparm -s --parameter-name="bind interfaces only" 2>/dev/null || true
  lpstat -p -a || true
  echo "Используйте только утверждённые ресурсы Samba; настройки сети не изменяются."
}
samba_client_ipv4(){
  local -a octets
  local octet
  [[ $1 =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
  IFS=. read -r -a octets <<< "$1"
  for octet in "${octets[@]}"; do
    ((octet <= 255)) || return 1
  done
  ((octets[0] > 0 && octets[0] != 127 && octets[0] < 224))
}

write_samba_print_defaults(){
  local addr=$1 client=$2
  cat <<EOF
[global]
    workgroup = WORKGROUP
    server role = standalone server
    interfaces = 127.0.0.1 $addr
    bind interfaces only = yes
    hosts allow = 127.0.0.1 $addr $client
    smb ports = 445
    server min protocol = SMB2_02
    load printers = no
    map to guest = Never
EOF
}

samba_share(){
  local p=${1:-} addr=${2:-} user resource dir tmp client service_action=reload
  local config=/etc/samba/smb.conf stock=/usr/share/samba/smb.conf
  local initialize=0 create_user=0 was_active=0
  need testparm && need smbd && need pdbedit || return 1
  if [[ -z $p ]]; then p=$(pick) || return 1; fi
  valid_queue "$p" || return 1
  if [[ ! -f $config || -L $config ]]; then
    warn "Нужен обычный файл конфигурации $config. Проверьте конфигурацию Samba."
    return 1
  fi
  testparm -s "$config" >/dev/null || return 1
  if cmp -s -- "$config" "$stock"; then
    if [[ -z $addr ]]; then
      warn "У Samba штатная конфигурация. Для первой настройки выберите пункт 12."
      return 1
    fi
    initialize=1
    service_action=restart
    info "Обнаружена штатная конфигурация Samba. Мастер может настроить доступ к одному принтеру по SMB2."
    read -rp "Согласованный IPv4 компьютера Windows: " client || return 1
    if ! samba_client_ipv4 "$client" || [[ $client == "$addr" ]]; then
      warn "Введите IPv4 компьютера Windows, с которого будут печатать."
      return 1
    fi
  else
    [[ $(testparm -s --parameter-name="bind interfaces only" "$config" 2>/dev/null) == Yes ]] ||
      { warn "В $config укажите согласованные interfaces и bind interfaces only = yes."; return 1; }
    [[ -n $(testparm -s --parameter-name="interfaces" "$config" 2>/dev/null) ]] ||
      { warn "В $config не указаны согласованные интерфейсы Samba."; return 1; }
    case "$(testparm -s --parameter-name="server min protocol" "$config" 2>/dev/null)" in
      SMB2*|SMB3*) ;;
      *) warn "В $config требуется server min protocol = SMB2_02 или выше."; return 1;;
    esac
    [[ $(testparm -s --parameter-name="load printers" "$config" 2>/dev/null) == No ]] ||
      { warn "В $config требуется load printers = no для публикации одной очереди."; return 1; }
  fi

  read -rp "Утверждённое имя ресурса Samba: " resource || return 1
  valid_queue "$resource" || { warn "Недопустимое имя ресурса."; return 1; }
  case "${resource,,}" in global|printers|print\$|homes|ipc\$) warn "Зарезервированное имя."; return 1;; esac
  if testparm -s --section-name="$resource" "$config" >/dev/null 2>&1; then
    warn "Ресурс $resource уже существует. Выберите другое имя."
    return 1
  fi
  read -rp "Утверждённое имя локального пользователя для печати: " user || return 1
  if ! [[ $user =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && $user != root ]] || ! getent passwd "$user" >/dev/null; then
    warn "Нужна существующая локальная учётная запись пользователя печати."
    return 1
  fi
  if ! pdbedit -L -u "$user" >/dev/null 2>&1; then
    if ((initialize == 0)); then
      warn "У пользователя $user нет учётной записи Samba. Администратор может добавить её командой sudo smbpasswd -a $user."
      return 1
    fi
    need smbpasswd || return 1
    create_user=1
  fi
  [[ -d /var/spool/samba ]] || { warn "Нет каталога спулинга Samba /var/spool/samba. Проверьте установку пакета."; return 1; }

  if systemctl is-active --quiet smbd; then
    was_active=1
  else
    service_action=start
  fi
  if ((initialize)); then
    info "Штатный smb.conf будет сохранён в резервную копию. Мастер настроит ресурс $resource для пользователя $user и клиента $client."
    info "Samba будет принимать SMB2 на адресе $addr. Штатные общие ресурсы заменит одна очередь печати."
    if ((create_user)); then info "Для $user мастер предложит задать отдельный пароль Samba."; fi
  fi
  case $service_action in
    start) confirm_ru "Опубликовать ресурс и запустить Samba?" || return 1;;
    restart) confirm_ru "Опубликовать ресурс и перезапустить Samba с этими параметрами?" || return 1;;
    reload) confirm_ru "Опубликовать ресурс и перечитать настройки работающей Samba?" || return 1;;
  esac

  dir=$(mktemp -d /var/backups/astraprintfix-samba.XXXXXXXX) || return 1
  cp -a -- "$config" "$dir/smb.conf" || return 1
  tmp=$(mktemp /etc/samba/.printfix.XXXXXXXX) || return 1
  cp -a -- "$dir/smb.conf" "$tmp" || { rm -f -- "$tmp"; return 1; }
  if ((initialize)) && ! write_samba_print_defaults "$addr" "$client" > "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if ! printf "\n[%s]\n    printable = yes\n    printing = cups\n    printer name = %s\n    path = /var/spool/samba\n    guest ok = no\n    valid users = %s\n    browseable = no\n" "$resource" "$p" "$user" >> "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if ! testparm -s "$tmp" >/dev/null; then rm -f -- "$tmp"; warn "Samba отклонила подготовленную конфигурацию."; return 1; fi
  if ! cmp -s -- "$config" "$dir/smb.conf" || { ((initialize)) && ! cmp -s -- "$config" "$stock"; }; then
    rm -f -- "$tmp"
    warn "Конфигурация Samba изменилась во время настройки. Повторите запуск мастера."
    return 1
  fi
  if ((create_user)) && ! smbpasswd -a "$user"; then
    rm -f -- "$tmp"
    warn "Не удалось создать учётную запись Samba для $user."
    return 1
  fi
  mv -f -- "$tmp" "$config" || { rm -f -- "$tmp"; return 1; }
  if ! systemctl "$service_action" smbd || ! systemctl is-active --quiet smbd; then
    if cp -a -- "$dir/smb.conf" "$config" &&
      { if ((was_active)); then systemctl "$service_action" smbd; else systemctl stop smbd; fi; }; then
      warn "Публикация не удалась. Прежняя конфигурация Samba восстановлена."
    else
      warn "Не удалось восстановить рабочую конфигурацию Samba. Резервная копия — $dir/smb.conf."
    fi
    return 1
  fi
  ok "Ресурс создан. Резервная копия: $dir"
  LAST_RESOURCE=$resource
  LAST_SAMBA_USER=$user
  [[ -n ${1:-} ]] && return 0
  printf 'Адрес для Windows: \\\\<разрешённый-IP>\\%s\n' "$resource"
  echo "Замените <разрешённый-IP> согласованным адресом Astra и установите совместимый драйвер на Windows."
}

printer_status(){
  local p="$1" st ac jobs rc=0
  echo "Принтер: $p"
  st=$(lpstat -p "$p" 2>/dev/null) || { warn "Очередь печати недоступна."; return 1; }
  ac=$(lpstat -a "$p" 2>/dev/null) || { warn "Не удалось проверить приём заданий."; return 1; }
  case "$st" in
    *" is idle."*) ok "Очередь ожидает печати.";;
    *" now printing "*) ok "Выполняется задание печати.";;
    *" disabled "*) warn "Очередь остановлена. Проверьте состояние принтера."; rc=1;;
    *) warn "Состояние очереди не определено."; rc=1;;
  esac
  case "$ac" in
    *" not accepting "*) warn "Очередь не принимает задания."; rc=1;;
    *" accepting requests "*) ok "Приём заданий разрешён.";;
    *) warn "Приём заданий не подтверждён."; rc=1;;
  esac
  if jobs=$(lpstat -o "$p" 2>/dev/null); then
    printf "Заданий в очереди: %s\n" "$(printf '%s\n' "$jobs" | awk 'NF{n++} END{print n+0}')"
  else warn "Не удалось проверить задания."; rc=1; fi
  if ((rc == 0)); then ok "Очередь CUPS готова к приёму печати."; fi
  echo "Наличие бумаги, состояние USB и фактическую печать этот статус не гарантирует."
  return "$rc"
}
readiness(){
  local p rc=0
  echo "========== ПРОВЕРКА ГОТОВНОСТИ =========="
  if systemctl is-active --quiet cups; then ok "Служба печати CUPS работает."; else warn "CUPS не работает."; rc=1; fi
  if systemctl is-active --quiet smbd; then ok "Samba работает."; else warn "Samba не запущена."; rc=1; fi
  if command -v testparm >/dev/null && testparm -s >/dev/null 2>&1; then ok "Конфигурация Samba читается."; else warn "Конфигурация Samba не проверена."; rc=1; fi
  if systemctl is-active --quiet astraprintfix.timer; then ok "Автоматическая проверка включена."; else echo "Автоматическая проверка выключена."; fi
  if [[ -n ${1:-} ]]; then printer_status "$1" || rc=1
  else
    local -a qs; mapfile -t qs < <(queues)
    if ((${#qs[@]} == 0)); then warn "Принтеры не найдены."; rc=1; fi
    for p in "${qs[@]}"; do printer_status "$p" || rc=1; done
  fi
  if ((rc == 0)); then ok "Локальные проверки пройдены."; else warn "Есть проблемы или непроверенные параметры."; fi
  echo "Доступ с Windows и наличие драйвера проверяются пробной печатью на клиенте."
  return "$rc"
}


run_step(){
  local label="$1" rc
  shift
  printf '\n--- %s ---\n' "$label"
  if "$@"; then
    ok "$label: выполнено успешно."
  else
    rc=$?
    printf '[ОШИБКА] %s: код %s.\n' "$label" "$rc" >&2
    return "$rc"
  fi
}
repair_printer(){
  local p answer rc=0 st ac
  if ! systemctl is-active --quiet cups; then
    warn "Служба CUPS остановлена."
    read -rp "Запустить службу печати? (да/нет): " answer || return 1
    if [[ $answer == да || $answer == д || $answer == yes ]]; then
      run_step "Запуск CUPS" systemctl start cups || return 1
    else return 1; fi
  fi
  run_step "Проверка службы CUPS" systemctl is-active --quiet cups || return 1
  p=$(pick) || return 1
  valid_queue "$p" || return 1
  echo "Проверяем принтер: $p"
  run_step "Проверка очереди" lpstat -p "$p" -l || return 1
  run_step "Проверка приёма заданий" lpstat -a "$p" || return 1
  run_step "Проверка заданий" lpstat -o "$p" || rc=1
  run_step "Проверка подключения" lpstat -v "$p" || rc=1
  if [[ -r /etc/cups/ppd/$p.ppd ]]; then
    if command -v cupstestppd >/dev/null; then
      run_step "Проверка файла драйвера PPD" cupstestppd -q "/etc/cups/ppd/$p.ppd" || rc=1
    else echo "Проверка PPD пропущена: утилита cupstestppd не установлена."; fi
  else echo "PPD отсутствует или используется печать без PPD; требуется проверка модели."; fi
  st=$(lpstat -p "$p" 2>/dev/null) || return 1
  ac=$(lpstat -a "$p" 2>/dev/null) || return 1
  if [[ $st == *" disabled "* || $ac == *" not accepting "* ]]; then
    warn "Очередь остановлена или не принимает задания."
    echo "Проверьте бумагу, крышку, замятие, питание и USB. Не возобновляйте очередь, если она остановлена администратором."
    read -rp "Причина устранена, возобновление разрешено? (да/нет): " answer || return 1
    if [[ $answer == да || $answer == д || $answer == yes ]]; then
      if [[ $st == *" disabled "* ]]; then run_step "Возобновление очереди" cupsenable "$p" || rc=1; fi
      if [[ $ac == *" not accepting "* ]]; then run_step "Разрешение приёма заданий" cupsaccept "$p" || rc=1; fi
    else rc=1; fi
  fi
  run_step "Повторная проверка принтера" printer_status "$p" || rc=1
  if ((rc == 0)) && [[ $st == *" disabled "* || $ac == *" not accepting "* ]]; then
    printf '[ИСПРАВЛЕНО] Очередь возобновлена и принимает задания.\n'
  fi
  if ((rc == 0)); then
    read -rp "Отправить пробную страницу? (да/нет): " answer || return 1
    if [[ $answer == да || $answer == д || $answer == yes ]]; then
      if [[ -r /usr/share/cups/data/testprint ]]; then
        if run_step "Отправка пробной страницы" lp -d "$p" /usr/share/cups/data/testprint; then
          info "Проверьте, вышла ли пробная страница."
        else
          rc=1
        fi
      else warn "Стандартный файл пробной страницы не найден."; rc=1; fi
    fi
  fi
  if ((rc == 0)); then ok "Программные проверки завершены успешно."; else warn "Остались ошибки. Проверьте сообщения выше."; fi
  return "$rc"
}
confirmed_ipv4(){
  local addr
  echo "Доступные IPv4-адреса Astra (выберите только согласованный адрес):" >&2
  ip -br -4 addr show scope global >&2 || return 1
  read -rp "Введите согласованный IP Astra для подключения Windows: " addr || return 1
  if ! [[ $addr =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    ! ip -o -4 addr show scope global | awk -v addr="$addr" '{split($4,a,"/"); if (a[1]==addr) found=1} END{exit !found}'; then
    warn "Адрес не подтверждён как локальный IP Astra."
    return 1
  fi
  printf '%s\n' "$addr"
}
windows_instructions(){
  local addr=$1 resource=$2 user=$3
  echo
  echo "========== ЧТО ДЕЛАТЬ НА ПК ОЭП =========="
  printf 'Адрес принтера: \\\\%s\\%s\n' "$addr" "$resource"
  echo "1. На Windows 7 нажмите Win+R."
  printf '2. Введите: \\\\%s\\%s и нажмите Enter.\n' "$addr" "$resource"
  echo "3. При запросе введите имя пользователя Samba $user и выданный администратором пароль."
  echo "4. Выберите установленный совместимый драйвер или установите утверждённый драйвер."
  echo "5. Откройте Устройства и принтеры, свойства принтера и напечатайте пробную страницу."
  echo "6. Если адрес недоступен, сообщите администратору ОЭП. Не меняйте сетевые ограничения."
  echo "Доступ и физическая печать с Windows пока не подтверждены."
}

wizard_queue(){
  local entries device p
  local -a choices
  entries=$(queues) || true
  if [[ -n $entries ]]; then
    mapfile -t choices <<< "$entries"
    choose "${choices[@]}"
    return
  fi

  lpstat -r >&2 || return 1
  entries=$(lpinfo -v | awk '$1 == "direct" && $2 ~ /^usb:\/\// {print $2}') || return 1
  if [[ -z $entries ]]; then
    warn "Очередей и подключённых USB-принтеров нет. Подключите USB-принтер или создайте сетевую очередь в пункте 2 или 3."
    return 1
  fi
  confirm_ru "Создать очередь для подключённого USB-принтера?" || return 1
  mapfile -t choices <<< "$entries"
  device=$(choose "${choices[@]}") || return 1
  read -rp "Локальное имя новой очереди: " p || return 1
  install_queue "$p" "$device" >&2 || return 1
  printf '%s\n' "$p"
}

setup_thin_client(){
  local p addr
  echo "Настройка принтера для тонкого клиента Windows 7 / ОЭП."
  echo "Подготовьте согласованные IPv4-адреса Astra и ПК Windows, а также имя локального пользователя печати."
  if ! systemctl is-active --quiet cups; then
    confirm_ru "CUPS остановлена. Запустить службу печати?" || return 1
    run_step "Запуск CUPS" systemctl start cups || return 1
  fi
  p=$(wizard_queue) || { warn "Принтер не выбран."; return 1; }
  valid_queue "$p" || { warn "Имя очереди не поддерживается."; return 1; }
  addr=$(confirmed_ipv4) || return 1
  echo "Выбран принтер: $p"
  echo "[1/5] Проверка и установка Samba"
  run_step "Установка или проверка Samba" samba_packages || return 1
  need smbd || return 1; need smbclient || return 1; need testparm || return 1
  echo "[2/5] Проверка служб и конфигурации"
  systemctl is-active --quiet cups || { warn "CUPS не запущена. Обратитесь к администратору."; return 1; }
  run_step "Чтение конфигурации Samba" samba_config_valid || return 1
  run_step "Состояние выбранного принтера" printer_status "$p" || return 1
  run_step "Подключение выбранной очереди" lpstat -v "$p" || return 1
  if [[ -r /etc/cups/ppd/$p.ppd ]] && command -v cupstestppd >/dev/null; then
    run_step "Проверка драйвера PPD" cupstestppd -q "/etc/cups/ppd/$p.ppd" || return 1
  fi
  echo "[3/5] Публикация выбранного принтера"
  run_step "Публикация принтера" samba_share "$p" "$addr" || return 1
  echo "[4/5] Настройка повторной печати"
  if confirm_ru "Включить повтор заданий после ошибки? Возможна повторная печать отдельных страниц."; then
    run_step "Настройка повторной печати" configure_for_queue "$p" || return 1
  fi
  echo "[5/5] Автоматическая проверка службы печати"
  if confirm_ru "Включить автоматический контроль CUPS?"; then install_watch || return 1; fi
  run_step "Итоговая проверка" readiness "$p" || { warn "Ресурс был настроен, но итоговая проверка выявила проблему."; return 1; }
  ok "Настройка на Astra завершена. Доступ с Windows ещё не проверен."
  windows_instructions "$addr" "${LAST_RESOURCE:?}" "${LAST_SAMBA_USER:?}"
}

menu_loop(){
  local ch
while true; do
  printf "\n========== ASTRA PRINTFIX 3.0.2 ==========\n\n--- ПОДКЛЮЧЕНИЕ ПРИНТЕРОВ ---\n1) Дать другим компьютерам печатать на моём принтере (CUPS / IPP)\n2) Подключить к этому Linux принтер с компьютера Windows\n3) Подключить к этому Linux принтер с другого Linux\n\n--- ЕСЛИ ПРИНТЕР ПЛОХО РАБОТАЕТ ---\n4) Проверить принтеры, драйверы и службу печати\n5) Настроить повтор печати после ошибки (бумага, замятие и др.)\n6) Включить автоматическую проверку и запуск службы печати\n7) Выключить автоматическую проверку\n8) Посмотреть журнал работы автоматической проверки\n\n--- ДЛЯ ТОНКОГО КЛИЕНТА WINDOWS 7 / ОЭП (SAMBA) ---\n9) Установить Samba, если её ещё нет\n10) Проверить, готова ли Samba к работе\n11) Открыть мой принтер для Windows через Samba\n12) Полная настройка принтера для тонкого клиента Windows 7 (мастер)\n13) Проверить готовность принтеров и служб (отчёт на русском)\n14) Проверить принтер, исправить очередь и отправить пробную страницу\n    Первый запуск: выберите 12.\n    Нужны разрешённый сетевой интерфейс и учётная запись Samba.\n\n0) Выйти из программы\n========================================\n"
  read -rp "Введите номер нужного действия и нажмите Enter: " ch || exit 0
  case "$ch" in
    1) run_step "Настройка общего доступа CUPS" share || true;;
    2) run_step "Подключение принтера Windows" connect_windows || true;;
    3) run_step "Подключение принтера Linux" connect_linux || true;;
    4) run_step "Сбор диагностических данных" diagnose || true;;
    5) run_step "Настройка повторной печати" configure || true;;
    6) if confirm_ru "Установить и запустить таймер автоматической проверки?"; then run_step "Включение автоконтроля" install_watch || true; fi;;
    7) if confirm_ru "Остановить и отключить таймер автоматической проверки?"; then run_step "Отключение автоконтроля" systemctl disable --now astraprintfix.timer || true; fi;;
    8) run_step "Чтение журнала" journalctl -t astraprintfix -n 50 --no-pager || true;;
    9) run_step "Установка Samba" samba_packages || true;;
    10) run_step "Проверка Samba" samba_check || true;;
    11) run_step "Публикация принтера Samba" samba_share || true;;
    12) run_step "Мастер настройки ОЭП" setup_thin_client || true;;
    13) run_step "Проверка готовности" readiness || true;;
    14) run_step "Диагностика и восстановление принтера" repair_printer || true;;
    0) return 0;;
    *) warn "Неизвестный пункт";;
  esac
  echo
  read -rp "Нажмите Enter, чтобы вернуться в меню... " _ || exit 0
done
}

main(){
  if [[ ${1:-} == --repo-check ]]; then
    local rc=0
    os_release
    need apt-get && need apt-cache || return 1
    repo_dns_check || rc=1
    samba_repo_check || rc=1
    return "$rc"
  fi
  [[ $EUID -eq 0 ]] || exec sudo bash "$0" "$@"
  if [[ ${1:-} == --watch ]]; then watch_once; return; fi
  menu_loop
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
