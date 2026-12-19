# UltimaVPNandFirewall

**[Beryl AX GL-MT3000 и Beryl 7 GL-MT3600BE — единый установщик для OpenWrt 25](beryl-ax/README.md)**

## Полная установка Kolynchek VPN одной командой

Подключите роутер к интернету и войдите по SSH как `root`. На OpenWrt 25 с `apk` выполните в терминале роутера одну строку.

```sh
(f=$(mktemp /tmp/kolynchek.XXXXXX) || exit 1; trap 'rm -f "$f"' EXIT; wget -qO "$f" https://raw.githubusercontent.com/kolynchek/UltimaVPNandFirewall/main/beryl-ax/install-openwrt25.sh && sh "$f")
```

Команда установит зависимости, VPN и панель LuCI. При первом запуске откройте **LuCI → Network → Kolynchek VPN → Подписки**, вставьте ссылку и нажмите **Сохранить и запустить**. Повторная установка сохраняет настройки и кратковременно прерывает VPN.

[Прошивки Beryl 7](https://dl.gl-inet.com/router/mt3600be) · [Прошивки и контрольные суммы Beryl AX](beryl-ax/FIRMWARE.md) · [Установщик с Mac](beryl-ax/setup-mac.sh)

Для Beryl используйте файлы в папке beryl-ax. Корневой install.sh относится к предыдущему проекту.
