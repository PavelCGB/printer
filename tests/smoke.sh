#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=printer.sh
source ./printer.sh

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export TMPDIR=$tmp
calls=$tmp/calls
pass=0
fail(){
  printf 'FAIL: %s\n' "$*" >&2
  [[ ! -e $tmp/out ]] || cat "$tmp/out" >&2
  exit 1
}
match(){ grep -Fq -- "$1" "$tmp/out" || fail "ожидалось: $1"; }
rejected(){ if grep -Fq -- "$1" "$tmp/out"; then fail "лишний вывод: $1"; fi; }
passed(){ pass=$((pass + 1)); printf 'OK %s\n' "$1"; }

apt-get(){
  case " $* " in
    *" --print-uris "*)
      printf "'https://deb.astralinux.ru/test/InRelease' dest 0\n"
      printf "'https://download.astralinux.ru/test/InRelease' dest 0\n"
      printf "'https://download.astralinux.ru/test/other' dest 0\n"
      ;;
    *" update "*) printf 'apt-update\n' >> "$calls"; [[ ${apt_state:-} != stale ]];;
    *" -s install "*) printf 'apt-simulate\n' >> "$calls"; [[ ${apt_state:-} != dependencies ]];;
    *" install "*) printf 'apt-install\n' >> "$calls"; touch "$tmp/samba";;
    *) return 1;;
  esac
}
apt-cache(){
  if [[ ${apt_state:-} == missing ]]; then echo 'Candidate: (none)'
  else
    awk 'BEGIN {
      print "Candidate: 2:4.17.12"
      for (i=0; i<4096; i++) print "        900 https://download.astralinux.ru/test amd64 Packages"
    }'
  fi
}
timeout(){
  [[ $2 == getent ]] || return 1
  printf '%s\n' "$4" >> "$calls"
  [[ $4 != deb.astralinux.ru ]]
}
samba_is_installed(){ [[ -e $tmp/samba ]]; }

samba_packages <<< 'да
да' >"$tmp/out" 2>&1 || fail 'установка Samba'
[[ $(<"$calls") == $'apt-update\napt-simulate\napt-install' ]] || fail 'порядок вызовов APT'
passed 'Обновление, проверка кандидата, симуляция и установка'
: > "$calls"
samba_packages >"$tmp/out" 2>&1
[[ ! -s $calls ]] || fail 'обращение к APT при установленной Samba'
passed 'При установленной Samba пропускается APT'
rm -- "$tmp/samba"

: > "$calls"
if apt_state=stale samba_packages <<< $'да\n0' >"$tmp/out" 2>&1; then fail 'битый источник'; fi
match 'DNS не разрешает deb.astralinux.ru'
match 'DNS разрешает download.astralinux.ru'
[[ $(<"$calls") == $'apt-update\ndeb.astralinux.ru\ndownload.astralinux.ru' ]] || fail 'установка из старого кэша'
passed 'Ошибка обновления блокирует установку и показывает DNS активных источников'

if apt_state=missing samba_packages <<< $'да\n0' >"$tmp/out" 2>&1; then fail 'нет кандидата'; fi
match 'Нет кандидата APT для пакета samba'
passed 'Пакет без кандидата'
if apt_state=dependencies samba_packages <<< $'да\n0' >"$tmp/out" 2>&1; then fail 'ошибка зависимостей'; fi
match '[ОШИБКА] Проверка зависимостей Samba'
passed 'Неудовлетворённые зависимости'
printf 'deb [trusted=yes] file:/mnt/fixture stable main\n' > "$tmp/untrusted.list"
if approved_repo_install local <<< "$tmp/untrusted.list" >"$tmp/out" 2>&1; then fail 'источник trusted=yes'; fi
match 'Источник отключает проверку'
printf 'deb https://example.invalid/repo stable main\n' > "$tmp/online.list"
if approved_repo_install local <<< "$tmp/online.list" >"$tmp/out" 2>&1; then fail 'сетевой источник в локальном режиме'; fi
match 'выбранного типа источника'
passed 'Локальный режим отклоняет отключение подписей и сетевые источники'

lpstat(){
  case $1 in
    -p)
      case ${queue_state:-idle} in
        stopped) echo 'printer Queue disabled since Fri';;
        idle) echo 'printer Queue is idle. enabled since Fri';;
        missing) return 1;;
      esac
      ;;
    -a)
      if [[ ${queue_state:-idle} == stopped ]]; then echo 'Queue not accepting requests since Fri'
      else echo 'Queue accepting requests since Fri'; fi
      ;;
    -r|-o|-v) return 0;;
    *) return 1;;
  esac
}
lpadmin(){
  printf '%s\n' "$*" >> "$calls"
  [[ ${fail_lpadmin:-0} == 0 ]]
}
lpinfo(){
  if [[ $1 == -v ]]; then echo 'direct usb://HP/Test'; else echo 'mock.ppd HP Mock'; fi
}
backup(){ return 0; }
journalctl(){ return 0; }
systemctl(){
  if [[ $1 == is-active && ${*: -1} == cups && ${cups_state:-active} == stopped ]]; then
    [[ -e $tmp/cups ]]
  elif [[ $1 == start && $2 == cups ]]; then
    touch "$tmp/cups"
  fi
}
testparm(){ return 0; }
smbclient(){ return 0; }
smbd(){ return 0; }
ip(){
  case $1 in
    -br) echo 'eth0 UP 192.0.2.10/24';;
    -o) echo '2: eth0 inet 192.0.2.10/24 scope global eth0';;
  esac
}
logger(){ printf '%s\n' "$*" >> "$calls"; }
cupsenable(){ queue_state=idle; }
cupsaccept(){ queue_state=idle; }
export queue_state

printer_status Queue >"$tmp/out" 2>&1
match 'Очередь CUPS готова'
if queue_state=stopped printer_status Queue >"$tmp/out" 2>&1; then fail 'остановлена очередь'; fi
match 'Очередь не принимает задания'
passed 'Готовность и отказ при остановленной очереди'

fail_lpadmin=1
if run_step 'Проверка публикации' share <<< 'да' >"$tmp/out" 2>&1; then fail 'сбой lpadmin должен возвращать ошибку'; fi
match '[ОШИБКА] Проверка публикации'
rejected 'Windows: http'
unset fail_lpadmin
passed 'Сбой lpadmin не маскируется успешной публикацией'

: > "$calls"
queue_state=missing install_queue NetQueue ipp://linux.example/printers/Queue >"$tmp/out" 2>&1 || fail 'создание IPP-очереди'
[[ $(<"$calls") == '-p NetQueue -E -v ipp://linux.example/printers/Queue -o printer-is-shared=false -o printer-error-policy=retry-job -m everywhere' ]] ||
  fail 'общий доступ и политика задаются при создании IPP-очереди'
passed 'Параметры удалённой IPP-очереди передаются при создании'

cups_state=stopped watch_once
grep -Fq '[ИСПРАВЛЕНО]' "$calls" || fail 'восстановление CUPS'
passed 'Автоконтроль запускает остановленную службу'

# Подменяем функции, требующие доступа к каталогам /etc или драйверам хоста.
samba_share(){ LAST_RESOURCE=Share; LAST_SAMBA_USER=printuser; return 0; }
install_watch(){ return 0; }
install_queue(){ printf 'QUEUE %s %s\n' "$1" "$2"; }
smb_backend_available(){ return 0; }
touch "$tmp/samba"

samba_client_ipv4 192.0.2.15 || fail 'обычный IPv4 клиента'
for invalid in 0.0.0.0 127.0.0.1 192.0.2.256 192.0.2.01 192.0.2.0/24 224.0.0.1; do
  if samba_client_ipv4 "$invalid"; then fail "неподходящий адрес клиента: $invalid"; fi
done
write_samba_print_defaults 192.0.2.10 192.0.2.15 > "$tmp/out"
match 'interfaces = 127.0.0.1 192.0.2.10'
match 'hosts allow = 127.0.0.1 192.0.2.10 192.0.2.15'
match 'server min protocol = SMB2_02'
match 'load printers = no'
passed 'Штатная Samba ограничена согласованным интерфейсом и клиентом'

queue_state=missing wizard_queue <<< $'да\nUsbQueue' >"$tmp/out" 2>&1 || fail 'новая USB-очередь'
match 'QUEUE UsbQueue usb://HP/Test'
grep -qx 'UsbQueue' "$tmp/out" || fail 'имя новой USB-очереди'
passed 'Мастер предлагает создать очередь для найденного USB-принтера'

menu(){
  local input=$1 expected=$2
  menu_loop <<< "$input" >"$tmp/out" 2>&1 || fail "меню: $input"
  match "$expected"
  rejected '[ОШИБКА]'
}
menu $'1\nда\n\n0' 'Настройка общего доступа CUPS: выполнено'
menu $'2\nwindows.example\nShare\nQueue\n\n0' 'QUEUE Queue smb://windows.example/Share'
menu $'3\nlinux.example\nRemote\nQueue\n\n0' 'QUEUE Queue ipp://linux.example:631/printers/Remote'
menu $'4\n\n0' 'Сбор диагностических данных: выполнено'
menu $'5\n\n0' 'Настройка повторной печати: выполнено'
menu $'6\nда\n\n0' 'Включение автоконтроля: выполнено'
menu $'7\nда\n\n0' 'Отключение автоконтроля: выполнено'
menu $'8\n\n0' 'Чтение журнала: выполнено'
menu $'9\n\n0' 'Установка Samba: выполнено'
menu $'10\n\n0' 'Проверка Samba: выполнено'
menu $'11\n\n0' 'Публикация принтера Samba: выполнено'
menu $'12\n192.0.2.10\nнет\nнет\n\n0' 'Адрес принтера: \\192.0.2.10\Share'
match 'имя пользователя Samba printuser'
match 'Доступ и физическая печать с Windows пока не подтверждены'
menu $'13\n\n0' 'Проверка готовности: выполнено'
menu $'14\nнет\n\n0' 'Диагностика и восстановление принтера: выполнено'
menu '0' 'ASTRA PRINTFIX 3.0.1'
passed 'Все 15 пунктов меню с подменой системных команд'

printf '%s групп проверок пройдено.\n' "$pass"
