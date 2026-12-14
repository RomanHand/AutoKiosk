#!/bin/bash
set -e

# AutoKiosk deploy script: builds the Chromium kiosk from this repository.
# Based on the kiosk repo deployment (single script with an embedded
# Ansible playbook). Target OS: Debian 13.
#
# Usage:
#   sudo -E ./deploy_kiosk.sh
#
# Variables (all optional, see README.md):
#   TZ                  timezone (default Europe/Moscow)
#   EXIT_PASSWORD       password for the admin panel (Ctrl+Alt+K)
#   KIOSK_BLOCK_KEYS    block hotkeys via xbindkeys (default false)
#   KIOSK_BLOCK_TTY     block TTY switching / virtual consoles (default false)
#   KIOSK_REOPEN_CRON   cron schedule for hourly reopen (default "0 * * * *")
#   KIOSK_PROXY         default proxy for the kiosk browser (default empty)
#   KIOSK_PANEL_PORT    web panel port (default 8080)
#   KIOSK_LISTEN_IP     web panel listen address (default 0.0.0.0)

# Проверка прав root
if [ "$(id -u)" -ne 0 ]; then
  echo "Запустите скрипт с правами root!" >&2
  exit 1
fi

# Параметры по умолчанию (можно переопределить через ENV)
export TZ="${TZ:-Europe/Moscow}"
export EXIT_PASSWORD="${EXIT_PASSWORD:-ExitPass123!}"
export KIOSK_BLOCK_KEYS="${KIOSK_BLOCK_KEYS:-false}"
export KIOSK_BLOCK_TTY="${KIOSK_BLOCK_TTY:-false}"
export KIOSK_REOPEN_CRON="${KIOSK_REOPEN_CRON:-0 * * * *}"
export KIOSK_PROXY="${KIOSK_PROXY:-}"
export KIOSK_PANEL_PORT="${KIOSK_PANEL_PORT:-8080}"
export KIOSK_LISTEN_IP="${KIOSK_LISTEN_IP:-0.0.0.0}"

# Директория с исходниками приложения (main.py, kiosk.py, web/)
export KIOSK_SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 1. Установка Ansible
if ! command -v ansible &> /dev/null; then
  echo "Установка Ansible..."
  apt update
  apt install -y ansible
fi

# 2. Создание inventory-файла
cat > /tmp/kiosk_inventory.ini <<EOF
[local]
127.0.0.1 ansible_connection=local
EOF

# 3. Создание playbook
cat > /tmp/kiosk_setup.yml <<'EOF'
---
- name: Настройка AutoKiosk (Chromium)
  hosts: all
  become: true
  vars:
    kiosk_username: "kiosk"
    kiosk_group: "{{ kiosk_username }}"
    src_dir: "{{ lookup('env', 'KIOSK_SRC_DIR') }}"
    app_dir: "/webview-server"
    www_dir: "{{ app_dir }}/www"
    config_dir: "/etc/webview-server"
    extension_dir: "/usr/local/share/autokiosk/extension"
    kiosk_timezone: "{{ lookup('env', 'TZ') }}"
    exit_password: "{{ lookup('env', 'EXIT_PASSWORD') }}"
    block_keys: "{{ lookup('env', 'KIOSK_BLOCK_KEYS') | bool }}"
    block_tty: "{{ lookup('env', 'KIOSK_BLOCK_TTY') | bool }}"
    reopen_cron: "{{ lookup('env', 'KIOSK_REOPEN_CRON') }}"
    proxy_server: "{{ lookup('env', 'KIOSK_PROXY') }}"
    panel_port: "{{ lookup('env', 'KIOSK_PANEL_PORT') }}"
    listen_ip: "{{ lookup('env', 'KIOSK_LISTEN_IP') }}"
  tasks:
    - name: Set timezone
      ansible.builtin.timezone:
        name: "{{ kiosk_timezone }}"

    - name: Create kiosk user
      ansible.builtin.user:
        name: "{{ kiosk_username }}"
        shell: /usr/bin/bash
        create_home: true

    - name: Install dependencies
      ansible.builtin.apt:
        name:
          - chromium
          - lightdm
          - xbindkeys
          - x11-utils
          - zenity
          - wget
          - python3-flask
          - python3-flask-sqlalchemy
          - python3-yaml
          - python3-screeninfo
        state: present
        update_cache: true

    - name: Create application directories
      ansible.builtin.file:
        path: "{{ item }}"
        state: directory
        owner: "{{ kiosk_username }}"
        group: "{{ kiosk_group }}"
        mode: "0755"
      loop:
        - "{{ app_dir }}"
        - "{{ www_dir }}"
        - "/usr/local/share/autokiosk"
        - "{{ extension_dir }}"

    - name: Create config directory
      ansible.builtin.file:
        path: "{{ config_dir }}"
        state: directory
        owner: root
        group: root
        mode: "0755"

    - name: Install panel server (main.py)
      ansible.builtin.copy:
        src: "{{ src_dir }}/main.py"
        dest: /usr/local/bin/wv-server
        owner: root
        group: root
        mode: "0755"

    - name: Install browser launcher (kiosk.py)
      ansible.builtin.copy:
        src: "{{ src_dir }}/kiosk.py"
        dest: /usr/local/bin/kiosk
        owner: root
        group: root
        mode: "0755"

    - name: Install web UI
      ansible.builtin.copy:
        src: "{{ src_dir }}/web/index.html"
        dest: "{{ www_dir }}/index.html"
        owner: "{{ kiosk_username }}"
        group: "{{ kiosk_group }}"
        mode: "0644"

    - name: Install panel config
      ansible.builtin.copy:
        dest: "{{ config_dir }}/config.yml"
        owner: root
        group: root
        mode: "0644"
        content: |
          network:
            port: {{ panel_port }}
            listen_ip: "{{ listen_ip }}"

          proxy:
            server: "{{ proxy_server }}"
            bypass_list: "localhost,127.0.0.1"
            pac_url: ""

    - name: Install Kiosk extension manifest
      ansible.builtin.copy:
        dest: "{{ extension_dir }}/manifest.json"
        owner: root
        group: root
        mode: "0644"
        content: |
          {
            "name": "Kiosk Mode",
            "description": "Kiosk Mode Extension",
            "version": "1.0",
            "manifest_version": 3,
            "permissions": ["tabs", "activeTab", "scripting"],
            "incognito": "split",
            "host_permissions": ["http://*/*","https://*/*"],
            "background": { "service_worker": "kiosk_extension.js" }
          }

    - name: Install Kiosk extension script
      ansible.builtin.copy:
        dest: "{{ extension_dir }}/kiosk_extension.js"
        owner: root
        group: root
        mode: "0644"
        content: |
          chrome.tabs.onCreated.addListener(function(tab) {
            chrome.tabs.remove(tab.id, function() { });
          });

    - name: Create kiosk .xsession
      ansible.builtin.copy:
        dest: /home/{{ kiosk_username }}/.xsession
        owner: "{{ kiosk_username }}"
        group: "{{ kiosk_group }}"
        mode: "0755"
        content: |
          #!/bin/bash

          LOGFILE=/tmp/kiosk.log

          log() {
              echo "$(date '+%F %T') | $*" >> "$LOGFILE"
          }

          log "START user=$(whoami) display=${DISPLAY:-unset} xauthority=${XAUTHORITY:-unset}"
          xset s off
          xset -dpms
          xset s noblank

          # Блокировка клавиш включается флагом KIOSK_BLOCK_KEYS при деплое
          if [ -f "$HOME/.xbindkeysrc" ]; then
              xbindkeys &
              log "xbindkeys started"
          fi

          exec /usr/local/bin/wv-server >> /tmp/wv-server.log 2>&1

    - name: Create desktop entry for kiosk session
      ansible.builtin.copy:
        dest: /usr/share/xsessions/kiosk.desktop
        mode: "0644"
        content: |
          [Desktop Entry]
          Type=Application
          Name=Kiosk
          Comment=Панель управления AutoKiosk и браузер Chromium
          Exec=/home/{{ kiosk_username }}/.xsession

    - name: Find other wayland sessions files
      ansible.builtin.find:
        paths: /usr/share/wayland-sessions
        file_type: file
      register: __extra_wayland_sessions

    - name: Delete extra wayland-sessions
      ansible.builtin.file:
        path: "{{ item.path }}"
        state: absent
      loop: "{{ __extra_wayland_sessions.files }}"
      when: __extra_wayland_sessions.matched | int > 0

    - name: Find other xsessions files
      ansible.builtin.find:
        paths: /usr/share/xsessions
        file_type: file
        excludes:
          - "kiosk.desktop"
      register: __extra_sessions

    - name: Delete extra xsessions
      ansible.builtin.file:
        path: "{{ item.path }}"
        state: absent
      loop: "{{ __extra_sessions.files }}"
      when: __extra_sessions.matched | int > 0

    - name: Configure lightdm autologin
      ansible.builtin.copy:
        dest: /etc/lightdm/lightdm.conf
        mode: "0644"
        content: |
          [LightDM]
          greeter-hide-users = True
          allow-user-switching = False

          [Seat:*]
          allow-guest=false
          autologin-user={{ kiosk_username }}
          autologin-user-timeout=30
          autologin-in-background=true
          autologin-session=kiosk

    - name: Ensure XFCE config dir exists
      ansible.builtin.file:
        path: "/home/{{ kiosk_username }}/.config/xfce4/xfconf/xfce-perchannel-xml/"
        state: directory
        owner: "{{ kiosk_username }}"
        group: "{{ kiosk_group }}"
        mode: "0755"

    - name: Configure XFCE settings (disable compositing, screensaver, power)
      ansible.builtin.copy:
        dest: "/home/{{ kiosk_username }}/.config/xfce4/xfconf/xfce-perchannel-xml/{{ item.name }}"
        owner: "{{ kiosk_username }}"
        group: "{{ kiosk_group }}"
        mode: "0644"
        content: "{{ item.content }}"
      loop:
        - { name: "xfwm4.xml", content: '<?xml version="1.0" encoding="UTF-8"?><channel name="xfwm4" version="1.0"><property name="general" type="empty"><property name="use_compositing" type="bool" value="false"/></property></channel>' }
        - { name: "xfce4-screensaver.xml", content: '<?xml version="1.0" encoding="UTF-8"?><channel name="screensaver" version="1.0"><property name="saver" type="empty"><property name="mode" type="uint" value="0"/><property name="lockEnabled" type="bool" value="false"/><property name="dpmsEnabled" type="bool" value="false"/></property></channel>' }
        - { name: "xfce4-power-manager.xml", content: '<?xml version="1.0" encoding="UTF-8"?><channel name="xfce4-power-manager" version="1.0"><property name="xfce4-power-manager" type="empty"><property name="power-button-action" type="empty"/><property name="lock-screen-suspend-hibernate" type="bool" value="false"/><property name="dpms-enabled" type="bool" value="false"/></property></channel>' }

    - name: Mask all TTYs
      ansible.builtin.systemd:
        name: "getty@tty{{ item }}.service"
        masked: true
        enabled: false
      loop: [1, 2, 3, 4, 5, 6]
      when: block_tty

    - name: Unmask TTYs
      ansible.builtin.systemd:
        name: "getty@tty{{ item }}.service"
        masked: false
      loop: [1, 2, 3, 4, 5, 6]
      when: not block_tty

    - name: Disable VT switching (Ctrl+Alt+Fx, Ctrl+Alt+Backspace)
      ansible.builtin.copy:
        dest: /etc/X11/xorg.conf.d/10-novtswitch.conf
        owner: root
        group: root
        mode: "0644"
        content: |
          Section "ServerFlags"
              Option "DontVTSwitch" "true"
              Option "DontZap" "true"
          EndSection
      when: block_tty

    - name: Remove VT switching block
      ansible.builtin.file:
        path: /etc/X11/xorg.conf.d/10-novtswitch.conf
        state: absent
      when: not block_tty

    - name: Ensure Chromium policy dir exists
      ansible.builtin.file:
        path: /etc/chromium/policies/managed
        state: directory
        owner: root
        group: root
        mode: "0755"

    - name: Chromium base policies
      ansible.builtin.copy:
        dest: /etc/chromium/policies/managed/kiosk.json
        owner: root
        group: root
        mode: "0644"
        content: |
          {
            "BrowserSignin": 0,
            "SyncDisabled": true,
            "SavingBrowserHistoryDisabled": true,
            "EditBookmarksEnabled": false,
            "DeveloperToolsDisabled": true,
            "TaskManagerEndProcessEnabled": false,
            "IncognitoModeAvailability": 1,
            "PasswordManagerEnabled": false,
            "TranslateEnabled": false,
            "PrintingEnabled": false,
            "SaveAsPdfEnabled": false,
            "PrintPreviewUseSystemDefaultPrinter": true,
            "DefaultBrowserSettingEnabled": false,
            "AutofillAddressEnabled": false,
            "AutofillCreditCardEnabled": false,
            "BookmarkBarEnabled": false,
            "BrowserAddPersonEnabled": false,
            "BackgroundModeEnabled": false
          }

    - name: Delete GNOME keyring
      ansible.builtin.apt:
        name: "gnome-keyring"
        state: absent
        autoremove: true
        purge: true

    - name: Create exit script
      ansible.builtin.copy:
        dest: /usr/local/bin/exit_kiosk.sh
        mode: "0755"
        content: |
          #!/bin/bash
          EXIT_PASS='{{ exit_password }}'

          # Запрос пароля
          ENTERED_PASS=$(zenity --entry \
            --title="Аутентификация" \
            --text="Введите пароль выхода:" \
            --hide-text)

          if [ "$ENTERED_PASS" == "$EXIT_PASS" ]; then
              # Выбор действия
              ACTION=$(zenity --list \
                --title="Выбор действия" \
                --text="Что вы хотите запустить?" \
                --column="Действие" \
                "Терминал" \
                "Настройки XFCE" \
                "Перезапустить сессию" \
                "Открыть логи киоска")

              case "$ACTION" in
                "Терминал")
                  xfce4-terminal &
                  ;;
                "Настройки XFCE")
                  xfce4-settings-manager &
                  ;;
                "Перезапустить сессию")
                  pkill -KILL -u {{ kiosk_username }} &
                  ;;
                "Открыть логи киоска")
                  xfce4-terminal --command="tail -n 200 /tmp/kiosk.log /tmp/wv-server.log /tmp/chromium.log" &
                  ;;
                *)
                  # Если пользователь закрыл окно выбора
                  exit 0
                  ;;
              esac
          else
              zenity --error --title="Ошибка" --text="Неверный пароль!"
          fi

    - name: Create xbindkeys config (hotkey blocking)
      ansible.builtin.copy:
        dest: /home/{{ kiosk_username }}/.xbindkeysrc
        owner: "{{ kiosk_username }}"
        group: "{{ kiosk_group }}"
        mode: "0750"
        content: |
          # Ctrl+Alt+K запускает exit_kiosk.sh
          "/usr/local/bin/exit_kiosk.sh"
              Control+Alt + k

          # Отключаем Ctrl+P (печать)
          "true"
            Control + p

          # Отключаем Ctrl+S (сохранение)
          "true"
            Control + s

          # Отключаем Ctrl+W (закрыть вкладку)
          "true"
            Control + w

          # Отключаем Ctrl+Shift+P (печать)
          "true"
            Control + Shift + p

          # Отключаем Ctrl+Shift+S (сохранение)
          "true"
            Control + Shift + s

          # Отключаем Ctrl+Shift+W (закрыть вкладку)
          "true"
            Control + Shift + w

          # Отключаем Ctrl+Shift+O
          "true"
            Control + Shift + o

          # Отключаем Ctrl+Shift+T
          "true"
            Control + Shift + t

          # Отключаем Ctrl+T
          "true"
            Control + t

          # Отключаем Alt+F4 (закрыть окно)
          "true"
            Alt + F4

          # Отключаем F1
          "true"
            F1

          # Отключаем Ctrl+F4
          "true"
            Control + F4

          # Отключаем среднюю кнопку мыши
          "true"
              b:2
      when: block_keys

    - name: Remove xbindkeys config
      ansible.builtin.file:
        path: /home/{{ kiosk_username }}/.xbindkeysrc
        state: absent
      when: not block_keys

    - name: Install periodic reopen cron job
      ansible.builtin.copy:
        dest: /etc/cron.d/autokiosk_reopen
        owner: root
        group: root
        mode: "0644"
        content: |
          # AutoKiosk: периодический перезапуск страницы через веб-панель
          {{ reopen_cron }} www-data wget --post-data='action=reopen' http://127.0.0.1:{{ panel_port }} -O /dev/null

EOF

# 4. Запуск playbook
echo "Запуск Ansible playbook..."
ANSIBLE_CONFIG=/tmp/ansible.cfg ansible-playbook \
  -i /tmp/kiosk_inventory.ini \
  /tmp/kiosk_setup.yml

# 5. Информация для администратора
echo -e "\n\033[1;32mНастройка завершена!\033[0m"
echo -e "Пароль админ-панели (Ctrl+Alt+K): \033[1;34m${EXIT_PASSWORD}\033[0m"
echo -e "Веб-панель: \033[1;34mhttp://<ip-киоска>:${KIOSK_PANEL_PORT}\033[0m"
echo -e "Крон-перезапуск: \033[1;34m${KIOSK_REOPEN_CRON}\033[0m"
echo -e "Прокси по умолчанию: \033[1;34m${KIOSK_PROXY:-не задан}\033[0m"
echo -e "Блокировка клавиш: \033[1;34m${KIOSK_BLOCK_KEYS}\033[0m"
echo -e "Блокировка TTY: \033[1;34m${KIOSK_BLOCK_TTY}\033[0m"
echo ""
echo "Перезагрузите систему, затем откройте URL в веб-панели."
