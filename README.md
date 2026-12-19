# UltimaVPNandFirewall

**[Beryl AX, Beryl 7 и Cudy TR3000 v1 — Kolynchek VPN 2.12.0 для OpenWrt 24 и 25](beryl-ax/README.md)**

На Cudy TR3000 v1 установщик автоматически выбирает [Cudy Lite](beryl-ax/README.md#cudy-lite).

[Cudy Lite 2.5.2 · экономия ОЗУ с SquashFS](beryl-ax/README.md#cudy-squashfs) включается отдельно.

[Tailscale в ОЗУ для Cudy Lite](beryl-ax/README.md#cudy-tailscale-ram) доступен с версии 2.5.3.

[Сравнение VPN-серверов по роутерам и сетям](beryl-ax/README.md#качество-серверов) доступно во вкладке «Роутеры».

[Поэтапное обновление роутеров](beryl-ax/README.md#поэтапное-обновление-роутеров) · тестовый роутер, 43 проверки и 15 минут наблюдения.

[История доступности и нагрузки](beryl-ax/README.md#история-доступности-и-нагрузки) · интернет, VPN, процессор, ОЗУ и уведомления об инцидентах.

[Карта устройств](beryl-ax/README.md#карта-устройств) · поиск по всем доступным роутерам, тип подключения и правило маршрутизации.

[Роли и временный доступ](beryl-ax/README.md#роли-и-временный-доступ) · наблюдение, диагностика, перезапуск VPN и журнал действий.

[Зашифрованные копии между роутерами](beryl-ax/README.md#копии-между-роутерами) · ручное и ежедневное сохранение, три версии и перенос на новый роутер.

[Управление через Telegram](beryl-ax/README.md#telegram-270) включается отдельно на одном роутере.

## Полная установка Kolynchek VPN одной командой

Подключите роутер к интернету и войдите по SSH как `root`. Beryl AX поддерживает OpenWrt 24.10.x с `opkg` и 25.12.x с `apk`. Для Beryl 7 используйте 25.12.x или 25.12-SNAPSHOT. Для Cudy TR3000 v1 R47 используйте стабильную OpenWrt 25.12.x и [компактный режим](beryl-ax/README.md#cudy). Один скрипт автоматически выбирает формат пакетов.

**Скопировать команду** — нажмите значок двух квадратов в правом верхнем углу блока, затем вставьте строку в терминал роутера и нажмите Enter.

```sh
(f=$(mktemp /tmp/kolynchek.XXXXXX) || exit 1; trap 'rm -f "$f"' EXIT; wget -qO "$f" https://raw.githubusercontent.com/kolynchek/UltimaVPNandFirewall/main/beryl-ax/install-openwrt25.sh && sh "$f")
```

Команда установит зависимости, VPN и панель LuCI. При первом запуске откройте **LuCI → Network → Kolynchek VPN → Подписки**, вставьте ссылку и нажмите **Сохранить и запустить**. Повторная установка сохраняет настройки и кратковременно прерывает VPN.

[Прошивки Beryl 7](https://dl.gl-inet.com/router/mt3600be) · [Прошивки и контрольные суммы Beryl AX](beryl-ax/FIRMWARE.md) · [Установщик с Mac](beryl-ax/setup-mac.sh)

Для Beryl используйте файлы в папке beryl-ax. Корневой install.sh относится к предыдущему проекту.
