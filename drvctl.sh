#!/usr/bin/env bash
# drvctl — чекер обновлений + установщик драйверов с TUI (Arch-семейство)
# Автоопределение: CPU Intel/AMD, GPU NVIDIA/AMD/Intel (в т.ч. гибридные ноутбуки).
#
#   drvctl.sh            интерактивное меню
#   drvctl.sh --debug    стартовать в DEBUG-режиме (ничего не ставится, только проверки)
#   drvctl.sh --check    без TUI: обновления + диагностика (stdout)
#   drvctl.sh --detect   только определение железа и профиля драйверов (работает на любом дистре)
#
# Зависимости: dialog (или whiptail), curl, pciutils, pacman-contrib, paru/yay для AUR
set -uo pipefail

DEBUG=0; MODE=menu
for a in "$@"; do
  case $a in
    -d|--debug) DEBUG=1 ;;
    --check)    MODE=check; DEBUG=1 ;;
    --detect)   MODE=detect ;;
    -h|--help)  sed -n '2,10p' "$0"; exit 0 ;;
  esac
done

PING_HOSTS=(archlinux.org aur.archlinux.org geo.mirror.pkgbuild.com 1.1.1.1)
MODPROBE_CONF=/etc/modprobe.d/nvidia.conf

UI=""
if command -v dialog >/dev/null; then UI=dialog
elif command -v whiptail >/dev/null; then UI=whiptail; fi
AUR=$(command -v paru || command -v yay || true)
command -v pacman >/dev/null && HAVE_PM=1 || HAVE_PM=0

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
REPORT="$TMP/report"; : >"$REPORT"

ok()   { printf '[ OK ] %s\n' "$*" >>"$REPORT"; }
warn() { printf '[WARN] %s\n' "$*" >>"$REPORT"; }
bad()  { printf '[FAIL] %s\n' "$*" >>"$REPORT"; }
info() { printf '       %s\n' "$*" >>"$REPORT"; }

mode_label() { ((DEBUG)) && echo "DEBUG: ничего не ставится" || echo "РАБОЧИЙ РЕЖИМ"; }
show() { # заголовок, файл
  local extra=(); [[ $UI == whiptail ]] && extra=(--scrolltext)
  $UI --title "$1" "${extra[@]}" --textbox "$2" 28 100
}
confirm() { $UI --title "$1" --yesno "$2" 12 72; }
menu() { $UI --title "drvctl · $(mode_label)" --menu "Выбери действие:" 22 76 9 "$@" 3>&1 1>&2 2>&3; }

aur_has() {
  curl -sfG --max-time 8 --data-urlencode "arg[]=$1" "https://aur.archlinux.org/rpc/v5/info" \
    | grep -q '"resultcount":1'
}
pkg_source() { # repo | aur | none
  if pacman -Si "$1" &>/dev/null; then echo repo
  elif aur_has "$1"; then echo aur
  else echo none; fi
}
kernel_base() { cat "/usr/lib/modules/$(uname -r)/pkgbase" 2>/dev/null || echo linux; }
KB=$(kernel_base)

# ═════════════ определение железа ═════════════
CPU_VENDOR=""; CPU_MODEL=""; GPU_LINES=(); STACKS=(); NOTES=()

add_stack() { local s; for s in "${STACKS[@]}"; do [[ $s == "$1" ]] && return; done; STACKS+=("$1"); }
has_stack() { local s; for s in "${STACKS[@]}"; do [[ $s == "$1" ]] && return 0; done; return 1; }

gpu_lines() { # DRVCTL_LSPCI=файл — подмена для тестов
  { if [[ -n ${DRVCTL_LSPCI:-} ]]; then cat "$DRVCTL_LSPCI"; else lspci -nn 2>/dev/null; fi; } \
    | grep -Ei 'vga compatible|3d controller|display controller'
}

add_nvidia() { # поколение определяем по кодовому имени чипа из pci.ids
  local raw code
  raw=$(sed -nE 's/.*NVIDIA Corporation ([A-Za-z0-9]+).*/\1/p' <<<"$1")
  code=${raw:0:2}
  case $code in
    TU|GA|AD|GB|GH) add_stack nvidia-open ;;
    GP|GM|GV)       add_stack nvidia-580xx ;;
    GK)             add_stack nvidia-470xx ;;
    GF)             add_stack nouveau; NOTES+=("NVIDIA Fermi ($raw): legacy 390xx не работает на современных ядрах → nouveau") ;;
    *)
      if [[ -z $raw || $raw == Device ]]; then
        add_stack nvidia-open
        NOTES+=("NVIDIA: поколение не определено (нет в pci.ids) → беру nvidia-open; проверь вручную (пункт 4)")
      else
        add_stack nouveau; NOTES+=("NVIDIA $raw: очень старая архитектура → nouveau")
      fi ;;
  esac
}

add_intel() {
  local re='Sandy Bridge|Ivy Bridge|Haswell|Bay Trail|HD Graphics [2-5]000|HD Graphics (2500|4200|4400|4600)|Core Processor Integrated Graphics|Mobile 4 Series'
  if [[ $1 =~ $re ]]; then add_stack intel-legacy; else add_stack intel; fi
}

detect_hw() {
  STACKS=(); NOTES=(); GPU_LINES=()
  CPU_VENDOR=${DRVCTL_CPU:-$(awk -F': *' '/^vendor_id/{print $2; exit}' /proc/cpuinfo 2>/dev/null)}
  CPU_MODEL=$(awk -F': *' '/^model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null)
  case $CPU_VENDOR in
    GenuineIntel) add_stack ucode-intel ;;
    AuthenticAMD) add_stack ucode-amd ;;
    *) NOTES+=("CPU вендор '${CPU_VENDOR:-?}': microcode пропущен") ;;
  esac
  command -v lspci >/dev/null || [[ -n ${DRVCTL_LSPCI:-} ]] || NOTES+=("lspci не найден (sudo pacman -S pciutils)")

  mapfile -t GPU_LINES < <(gpu_lines)
  local l has_nv=0 has_igpu=0
  for l in "${GPU_LINES[@]}"; do
    if   [[ $l == *"[10de:"* ]]; then has_nv=1; add_nvidia "$l"
    elif [[ $l == *"[1002:"* ]]; then has_igpu=1; add_stack amd
    elif [[ $l == *"[8086:"* ]]; then has_igpu=1; add_intel "$l"
    else add_stack mesa-base; NOTES+=("GPU не распознан (VM?): ${l#*: } → только базовый Mesa"); fi
  done
  if ((has_nv && has_igpu)) && { has_stack nvidia-open || has_stack nvidia-580xx || has_stack nvidia-470xx; }; then
    add_stack prime
    NOTES+=("Гибридная графика: добавлен nvidia-prime (запуск: prime-run <программа>)")
  fi
}

# ═════════════ наборы пакетов ═════════════
stack_req() {
  case $1 in
    ucode-intel)  echo "intel-ucode" ;;
    ucode-amd)    echo "amd-ucode" ;;
    nvidia-open)  echo "${KB}-headers dkms nvidia-open-dkms nvidia-utils nvidia-settings" ;;
    nvidia-580xx) echo "${KB}-headers dkms nvidia-580xx-dkms nvidia-580xx-utils nvidia-580xx-settings" ;;
    nvidia-470xx) echo "${KB}-headers dkms nvidia-470xx-dkms nvidia-470xx-utils nvidia-470xx-settings" ;;
    nouveau)      echo "mesa" ;;
    amd)          echo "mesa vulkan-radeon" ;;
    intel)        echo "mesa vulkan-intel intel-media-driver" ;;
    intel-legacy) echo "mesa vulkan-intel libva-intel-driver" ;;
    mesa-base)    echo "mesa" ;;
  esac
}
stack_opt() { # недоступный необязательный пакет пропускается без ошибки
  case $1 in
    nvidia-open)  echo "lib32-nvidia-utils" ;;
    nvidia-580xx) echo "lib32-nvidia-580xx-utils" ;;
    nvidia-470xx) echo "lib32-nvidia-470xx-utils" ;;
    nouveau)      echo "lib32-mesa vulkan-nouveau" ;;
    amd)          echo "lib32-mesa lib32-vulkan-radeon libva-mesa-driver linux-firmware-amdgpu" ;;
    intel)        echo "lib32-mesa lib32-vulkan-intel linux-firmware-intel" ;;
    intel-legacy) echo "lib32-mesa lib32-vulkan-intel" ;;
    prime)        echo "nvidia-prime" ;;
    mesa-base)    echo "lib32-mesa" ;;
  esac
}

REQ_PKGS=(); OPT_PKGS=(); REPO=(); AURL=(); MISSING=0
collect_pkgs() {
  REQ_PKGS=(); OPT_PKGS=(); local s p
  for s in "$@"; do
    for p in $(stack_req "$s"); do REQ_PKGS+=("$p"); done
    for p in $(stack_opt "$s"); do OPT_PKGS+=("$p"); done
  done
  ((${#REQ_PKGS[@]})) && mapfile -t REQ_PKGS < <(printf '%s\n' "${REQ_PKGS[@]}" | awk 'NF && !s[$0]++')
  ((${#OPT_PKGS[@]})) && mapfile -t OPT_PKGS < <(printf '%s\n' "${OPT_PKGS[@]}" | awk 'NF && !s[$0]++')
}
_cls() { # пакет, обязательный(1/0)
  case $(pkg_source "$1") in
    repo) REPO+=("$1"); ok "$1 (repo)" ;;
    aur)  AURL+=("$1"); ok "$1 (AUR)" ;;
    *)    if (($2)); then MISSING=1; bad "$1 недоступен"; else warn "$1 недоступен — пропускаю (необязательный)"; fi ;;
  esac
}
classify_pkgs() {
  REPO=(); AURL=(); MISSING=0; local p
  for p in "${REQ_PKGS[@]}"; do _cls "$p" 1; done
  for p in "${OPT_PKGS[@]}"; do _cls "$p" 0; done
  if ((${#AURL[@]})) && [[ -z $AUR ]]; then MISSING=1; bad "Нужен AUR-хелпер (paru/yay)"; fi
  return 0
}
validate_stacks() {
  local s n=0 nouv=0
  for s in "${STACKS[@]}"; do case $s in nvidia-*) n=$((n+1)) ;; nouveau) nouv=1 ;; esac; done
  ((n > 1)) && { bad "Выбрано несколько веток NVIDIA — оставь одну"; return 1; }
  ((n && nouv)) && { bad "nouveau конфликтует с проприетарным NVIDIA"; return 1; }
  return 0
}

hw_report() {
  local l n
  info "CPU: ${CPU_MODEL:-?} (${CPU_VENDOR:-?})"
  for l in "${GPU_LINES[@]}"; do info "GPU: ${l#*: }"; done
  ((${#GPU_LINES[@]})) || warn "GPU не найдены (нет pciutils? виртуалка?)"
  for n in "${NOTES[@]}"; do warn "$n"; done
  info "Профиль драйверов: ${STACKS[*]:-—}"
}

# ═════════════ 1. обновления ═════════════
check_updates() {
  : >"$REPORT"
  local out base inst loaded nvpkg nvinst=""
  if ((!HAVE_PM)); then warn "pacman не найден — проверка обновлений доступна только на Arch-семействе"; return; fi

  info "== Официальные репозитории =="
  if command -v checkupdates >/dev/null; then
    out=$(checkupdates 2>/dev/null)
    if [[ -n $out ]]; then warn "Доступно обновлений: $(wc -l <<<"$out")"; sed 's/^/       /' <<<"$out" >>"$REPORT"
    else ok "Репозитории: всё актуально"; fi
  else warn "checkupdates не найден (sudo pacman -S pacman-contrib)"; fi

  info ""; info "== AUR =="
  if [[ -n $AUR ]]; then
    out=$("$AUR" -Qua 2>/dev/null)
    if [[ -n $out ]]; then warn "Обновлений из AUR: $(wc -l <<<"$out")"; sed 's/^/       /' <<<"$out" >>"$REPORT"
    else ok "AUR: всё актуально"; fi
  else warn "AUR-хелпер (paru/yay) не найден"; fi

  info ""; info "== Ядро =="
  inst=$(pacman -Q "$KB" 2>/dev/null | awk '{print $2}')
  if [[ -z $inst ]]; then warn "Пакет ядра '$KB' не найден"
  elif [[ $(uname -r) == ${inst%%-*}* ]]; then ok "Запущено $(uname -r), совпадает с установленным ($inst)"
  else warn "Нужна перезагрузка: запущено $(uname -r), установлено $inst"; fi

  info ""; info "== NVIDIA =="
  for nvpkg in nvidia-utils nvidia-580xx-utils nvidia-470xx-utils; do
    nvinst=$(pacman -Q "$nvpkg" 2>/dev/null | awk '{print $2}'); [[ -n $nvinst ]] && break
  done
  if [[ -z $nvinst ]]; then info "Проприетарный NVIDIA-драйвер не установлен — пропуск"
  else
    loaded=$(awk '/NVRM version/ {for(i=1;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+/){print $i; exit}}' /proc/driver/nvidia/version 2>/dev/null)
    if [[ -z $loaded ]]; then warn "Установлен $nvpkg $nvinst, но модуль ядра не загружен"
    elif [[ ${nvinst%%-*} == "$loaded" ]]; then ok "Драйвер $loaded загружен и совпадает с установленным"
    else warn "Загружен $loaded, установлен ${nvinst%%-*} — нужна перезагрузка"; fi
  fi
}

# ═════════════ 2. железо ═════════════
show_hw() { detect_hw; : >"$REPORT"; hw_report; show "Железо и профиль драйверов" "$REPORT"; }

# ═════════════ 3/4. установка ═════════════
run_install() {
  local title=$1
  : >"$REPORT"
  hw_report; info ""
  if ((!HAVE_PM)); then bad "pacman не найден: установка пока только на Arch-семействе"; show "$title" "$REPORT"; return; fi
  if ((${#STACKS[@]} == 0)); then warn "Нечего ставить"; show "$title" "$REPORT"; return; fi
  if ! validate_stacks; then show "$title — ошибка" "$REPORT"; return; fi

  collect_pkgs "${STACKS[@]}"
  classify_pkgs
  info ""
  ((${#REPO[@]})) && info "sudo pacman -S --needed ${REPO[*]}"
  ((${#AURL[@]})) && info "$AUR -S --needed ${AURL[*]}"
  has_stack ucode-intel || has_stack ucode-amd && info "После microcode: обнови конфиг загрузчика (grub-mkconfig -o /boot/grub/grub.cfg)"
  has_stack nvidia-open || has_stack nvidia-580xx || has_stack nvidia-470xx && info "После NVIDIA: пункт «NVIDIA modeset» и перезагрузка"

  if ((DEBUG)); then info ""; info "DEBUG: ничего не установлено, пакеты только проверены."; show "$title (DEBUG)" "$REPORT"; return; fi
  if ((MISSING)); then show "$title — ошибка" "$REPORT"; return; fi
  show "$title — план" "$REPORT"
  confirm "$title" "Установить?" || return
  clear
  ((${#REPO[@]})) && sudo pacman -S --needed "${REPO[@]}"
  ((${#AURL[@]})) && "$AUR" -S --needed "${AURL[@]}"
  read -rp "Готово. Enter — вернуться в меню… "
}

install_auto() { detect_hw; run_install "Автоустановка драйверов"; }

install_manual() {
  detect_hw
  local st sel
  st() { has_stack "$1" && echo on || echo off; }
  sel=$($UI --title "Ручной выбор" --separate-output --checklist "Пробел — отметить (стоит то, что определилось):" 22 80 11 \
    ucode-intel  "Intel microcode"                              "$(st ucode-intel)" \
    ucode-amd    "AMD microcode"                                "$(st ucode-amd)" \
    nvidia-open  "NVIDIA open (Turing/GTX 16xx/RTX и новее)"    "$(st nvidia-open)" \
    nvidia-580xx "NVIDIA 580xx (Maxwell/Pascal/Volta, AUR)"     "$(st nvidia-580xx)" \
    nvidia-470xx "NVIDIA 470xx (Kepler, AUR)"                   "$(st nvidia-470xx)" \
    nouveau      "NVIDIA nouveau (открытый драйвер Mesa)"       "$(st nouveau)" \
    amd          "AMD GPU (Mesa/RADV)"                          "$(st amd)" \
    intel        "Intel GPU (Broadwell и новее, Arc)"           "$(st intel)" \
    intel-legacy "Intel GPU (старее Broadwell)"                 "$(st intel-legacy)" \
    mesa-base    "Только базовый Mesa (VM/неизвестная GPU)"     "$(st mesa-base)" \
    prime        "nvidia-prime (гибридная графика)"             "$(st prime)" \
    3>&1 1>&2 2>&3) || return
  STACKS=(); local s
  for s in $sel; do STACKS+=("$s"); done
  run_install "Ручная установка"
}

# ═════════════ modeset для Wayland/Hyprland ═════════════
conf_nvidia() {
  : >"$REPORT"
  local line='options nvidia_drm modeset=1 fbdev=1'
  if ((!HAVE_PM)); then warn "Только Arch-семейство"; show "NVIDIA modeset" "$REPORT"; return; fi
  if ! pacman -Q nvidia-utils &>/dev/null && ! pacman -Q nvidia-580xx-utils &>/dev/null && ! pacman -Q nvidia-470xx-utils &>/dev/null; then
    warn "Проприетарный NVIDIA-драйвер не установлен — настраивать нечего"
    show "NVIDIA modeset" "$REPORT"; return
  fi
  pacman -Q nvidia-470xx-utils &>/dev/null && line='options nvidia_drm modeset=1'   # fbdev — с 545+
  if [[ -f $MODPROBE_CONF ]] && grep -qF "$line" "$MODPROBE_CONF"; then ok "$MODPROBE_CONF уже содержит: $line"
  elif ((DEBUG)); then warn "DEBUG: $MODPROBE_CONF не изменён. Нужно записать: $line"
  else
    confirm "modeset" "Записать '$line' в $MODPROBE_CONF и пересобрать initramfs?" || return
    clear
    echo "$line" | sudo tee "$MODPROBE_CONF" >/dev/null && sudo mkinitcpio -P
    ok "Записано, initramfs пересобран. Нужна перезагрузка."
  fi
  [[ $(cat /sys/module/nvidia_drm/parameters/modeset 2>/dev/null) == Y ]] \
    && ok "nvidia_drm modeset активен сейчас" || warn "nvidia_drm modeset сейчас не активен"
  show "NVIDIA modeset" "$REPORT"
}

# ═════════════ диагностика (ничего не ставит) ═════════════
debug_checks() {
  : >"$REPORT"
  local h u code mirror age t line
  detect_hw

  info "== Железо =="; hw_report

  info ""; info "== Сеть: ping =="
  for h in "${PING_HOSTS[@]}"; do
    if ping -c1 -W2 "$h" &>/dev/null; then ok "ping $h"; else warn "ping $h без ответа (ICMP мог быть закрыт)"; fi
  done
  info ""; info "== Сеть: HTTP =="
  mirror=$(grep -m1 '^Server' /etc/pacman.d/mirrorlist 2>/dev/null | awk '{print $3}' | sed 's#\$repo#core#; s#\$arch#x86_64#')
  for u in https://archlinux.org "https://aur.archlinux.org/rpc/v5/info/yay" ${mirror:+"$mirror/core.db"}; do
    code=$(curl -s -o /dev/null -I -w '%{http_code}' --max-time 6 "$u")
    [[ $code =~ ^[23] ]] && ok "HTTP $code  $u" || bad "HTTP ${code:-000}  $u"
  done

  info ""; info "== Инструменты =="
  for t in pacman sudo curl lspci dkms checkupdates; do command -v "$t" >/dev/null && ok "$t" || warn "$t не найден"; done
  [[ -n $UI ]] && ok "TUI: $UI" || warn "dialog/whiptail не найдены"
  [[ -n $AUR ]] && ok "AUR-хелпер: $(basename "$AUR")" || warn "AUR-хелпер не найден"

  if ((HAVE_PM)); then
    info ""; info "== pacman =="
    [[ -e /var/lib/pacman/db.lck ]] && bad "Найден db.lck — другой pacman запущен или упал" || ok "db.lck отсутствует"
    grep -q '^\[multilib\]' /etc/pacman.conf 2>/dev/null && ok "multilib включён" || warn "multilib выключен — lib32-* будут пропущены (нужны для Steam/Wine)"
    if [[ -f /var/lib/pacman/sync/core.db ]]; then
      age=$(( ( $(date +%s) - $(stat -c %Y /var/lib/pacman/sync/core.db) ) / 86400 ))
      ((age > 3)) && warn "Базы pacman синхронизированы $age дн. назад (sudo pacman -Sy)" || ok "Базы pacman свежие ($age дн.)"
    else warn "Базы pacman не синхронизированы"; fi

    info ""; info "== Пакеты профиля: доступность (без установки) =="
    if ((${#STACKS[@]})); then collect_pkgs "${STACKS[@]}"; classify_pkgs; else warn "Профиль пуст"; fi
  fi

  info ""; info "== Драйверы в работе =="
  while IFS= read -r line; do info "$line"; done < <(lspci -nnk 2>/dev/null | grep -A3 -Ei 'vga compatible|3d controller|display controller' | grep -E 'VGA|3D|Display|Kernel driver in use')
  if lspci -nn 2>/dev/null | grep -qi '\[10de:' && command -v nvidia-smi >/dev/null; then
    if line=$(timeout 10 nvidia-smi -L 2>&1); then ok "nvidia-smi: $line"; else bad "nvidia-smi не работает: $line"; fi
    [[ $(cat /sys/module/nvidia_drm/parameters/modeset 2>/dev/null) == Y ]] && ok "nvidia_drm modeset=Y" || warn "nvidia_drm modeset не включён"
  fi
  if command -v dkms >/dev/null; then
    while IFS= read -r line; do info "dkms: $line"; done < <(dkms status 2>/dev/null)
  fi
  if command -v vulkaninfo >/dev/null; then
    while IFS= read -r line; do info "vulkan: $line"; done < <(timeout 15 vulkaninfo --summary 2>/dev/null | grep deviceName)
  else warn "vulkaninfo не найден (vulkan-tools)"; fi
  info "Сессия: ${XDG_SESSION_TYPE:-?} / ${XDG_CURRENT_DESKTOP:-?}"
}

# ═════════════ main ═════════════
case $MODE in
  detect) detect_hw; : >"$REPORT"; hw_report; cat "$REPORT"; exit 0 ;;
  check)  check_updates; cat "$REPORT"; echo; debug_checks; cat "$REPORT"; exit 0 ;;
esac

[[ -n $UI ]] || { echo "Нужен dialog или whiptail: sudo pacman -S dialog"; exit 1; }

while true; do
  c=$(menu \
    1 "Проверить обновления" \
    2 "Показать железо и подобранный профиль драйверов" \
    3 "Установить драйверы (автоопределение)" \
    4 "Установить драйверы (ручной выбор)" \
    5 "Настроить NVIDIA modeset (Wayland/Hyprland)" \
    6 "Диагностика: ping и проверка работоспособности" \
    7 "Переключить режим (сейчас: $(mode_label))" \
    0 "Выход") || break
  case $c in
    1) check_updates; show "Обновления" "$REPORT" ;;
    2) show_hw ;;
    3) install_auto ;;
    4) install_manual ;;
    5) conf_nvidia ;;
    6) debug_checks; show "Диагностика" "$REPORT" ;;
    7) DEBUG=$((1 - DEBUG)) ;;
    0) break ;;
  esac
done
clear
