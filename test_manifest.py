#!/usr/bin/env python3
"""Проверка plugin.json и структуры Lua-пакета «Онлайн-музыка» под YaJarvis 0.11.3+."""
import ipaddress
import json
import re
import sys
from pathlib import Path
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parent
VALID_CATEGORIES = {
    "assistant", "home", "media", "info", "productivity",
    "dev", "fun", "system", "other",
}
VALID_ICONS = {
    "puzzle", "shield", "cloud", "wifi", "home", "bolt", "music", "radio",
    "mic", "speaker", "voice", "moon", "heart", "search", "tune", "link",
    "list", "refresh", "play", "done",
}
ALLOWED_LUA_PERMISSIONS = {
    "commands", "tools", "events", "say", "ask", "transcribe",
    "network", "storage", "timers", "plugins", "spectrum", "udp",
    "station_diagnostics", "dialog",
}
VALID_SETTING_TYPES = {"text", "textarea", "password", "bool", "select", "number", "range"}
OFFICIAL_IDS = {
    "chatgpt", "openai", "gemini", "grok", "elevenlabs", "homeassistant",
    "yandexhome", "smartlife", "xiaomi", "vpn", "youtube", "training", "vosk",
    "yandex-music", "telegram", "weather", "currency", "dice",
}


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    raise SystemExit(1)


def valid_id(value):
    return isinstance(value, str) and 2 <= len(value) <= 32 and re.fullmatch(
        r"[a-z0-9][a-z0-9-]*", value
    ) is not None


def valid_network_rule(rule):
    if not isinstance(rule, str) or not rule or any(c.isspace() for c in rule):
        return False
    try:
        ipaddress.ip_network(rule, strict=False)
        return True
    except ValueError:
        pass
    if "://" in rule:
        parsed = urlparse(rule)
        return parsed.scheme in {"http", "https"} and bool(parsed.hostname)
    if rule.startswith("*."):
        host = rule[2:]
        try:
            ipaddress.ip_address(host)
            return False
        except ValueError:
            pass
        return bool(re.fullmatch(r"[A-Za-z0-9.-]+", host))
    return bool(re.fullmatch(r"[A-Za-z0-9.-]+", rule))


def main():
    manifest = json.loads((ROOT / "plugin.json").read_text(encoding="utf-8"))
    main_name = manifest.get("main")
    main_lua = ROOT / main_name if isinstance(main_name, str) else None
    if not main_lua or not main_lua.is_file():
        fail(f"нет файла {main_name!r}")
    if main_lua.stat().st_size > 512 * 1024:
        fail("main.lua больше 512 КБ")

    pid = manifest.get("id")
    if not valid_id(pid) or pid in OFFICIAL_IDS:
        fail(f"некорректный или зарезервированный id {pid!r}")
    for field in ("name", "version", "description", "author"):
        if not str(manifest.get(field, "")).strip():
            fail(f"пустое поле {field}")
    if not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})", str(manifest.get("author", ""))):
        fail(f"author должен быть GitHub-логином: {manifest.get('author')!r}")
    if not re.fullmatch(r"\d+\.\d+\.\d+", str(manifest.get("version", ""))):
        fail("version должен быть SemVer")
    if manifest.get("kind") != "lua" or manifest.get("main") != "main.lua":
        fail("ожидается kind=lua и main=main.lua")
    if manifest.get("api") != 1:
        fail("для Lua ожидается api=1")
    if manifest.get("category") not in VALID_CATEGORIES:
        fail(f"некорректная category {manifest.get('category')!r}")
    if manifest.get("icon") not in VALID_ICONS:
        fail(f"некорректная icon {manifest.get('icon')!r}")
    min_core = manifest.get("min_core", "")
    if not re.fullmatch(r"\d+\.\d+\.\d+", min_core) or tuple(
        map(int, min_core.split("."))
    ) < (0, 11, 3):
        fail(f"min_core {min_core!r} должен быть не ниже 0.11.3 (jarvis.audio)")

    if manifest.get("provides") != ["music"]:
        fail(f"provides должен быть ровно ['music']: {manifest.get('provides')!r}")
    permissions = manifest.get("permissions", [])
    expected_permissions = {"commands", "network", "timers", "storage", "tools"}
    if set(permissions) != expected_permissions or len(permissions) != len(expected_permissions):
        fail(f"permissions должны быть ровно {sorted(expected_permissions)}: {permissions!r}")
    extra = set(permissions) - ALLOWED_LUA_PERMISSIONS
    if extra:
        fail(f"неизвестные permissions: {sorted(extra)}")

    rules = manifest.get("network_allow", [])
    if not rules:
        fail("network_allow не должен быть пустым для сетевого плагина")
    for rule in rules:
        if not valid_network_rule(rule):
            fail(f"некорректное правило network_allow: {rule!r}")
    for required in (
        "api.deezer.com", "cdnt-preview.dzcdn.net", "cdn-images.dzcdn.net",
        "api.openverse.org", "prod-1.storage.jamendo.com",
        "archive.org", "*.archive.org",
        "stream.radioparadise.com", "icecast.anon.fm", "onair.armisa.it",
        "stream-eurodance90.fr", "mangoradio.stream.laut.fm",
        "liveradio.swr.de", "dispatcher.rndfnk.com", "*.rndfnk.com",
    ):
        if required not in rules:
            fail(f"нет правила {required} в network_allow")
    for bad in rules:
        if bad.startswith("http://"):
            fail(f"в network_allow только HTTPS: {bad!r}")

    settings = manifest.get("settings", [])
    if not isinstance(settings, list):
        fail("settings должен быть массивом")
    seen_keys = set()
    by_key = {}
    for s in settings:
        if not isinstance(s, dict):
            fail("элемент settings должен быть объектом")
        key = s.get("key", "")
        if not re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", key) or key in seen_keys:
            fail(f"некорректный или повторный ключ settings: {key!r}")
        seen_keys.add(key)
        by_key[key] = s
        if not str(s.get("label", "")).strip():
            fail(f"settings.{key}: пустой label")
        kind = s.get("type", "")
        if kind not in VALID_SETTING_TYPES:
            fail(f"settings.{key}: неизвестный тип {kind!r}")
        if kind == "select" and not s.get("options"):
            fail(f"settings.{key}: select без options")
        if kind == "number":
            lo, hi = s.get("min"), s.get("max")
            if lo is not None and hi is not None and hi <= lo:
                fail(f"settings.{key}: max должен быть больше min")

    for key, kind in (("source", "select"), ("radio", "bool"), ("save", "bool")):
        if key not in by_key:
            fail(f"нет настройки {key}")
        if by_key[key].get("type") != kind:
            fail(f"настройка {key} должна быть {kind}")
    if set(by_key["source"].get("options", [])) != {"auto", "deezer", "jamendo", "archive"}:
        fail("source: неожиданные варианты")
    if by_key["source"].get("default") != "auto":
        fail("source: default должен быть auto")
    if by_key["radio"].get("default") is not True:
        fail("radio: default должен быть true")
    if by_key["save"].get("default") is not True:
        fail("save: default должен быть true")

    actions = manifest.get("actions", [])
    if not actions or len(actions) > 16:
        fail("actions должно быть от 1 до 16")
    seen_actions = set()
    for action in actions:
        aid = action.get("id", "")
        if not valid_id(aid) or aid in seen_actions:
            fail(f"некорректный или повторный action id {aid!r}")
        seen_actions.add(aid)
        label = str(action.get("label", "")).strip()
        if not label or len(label) > 120:
            fail(f"некорректный label действия {aid!r}")
    for required in ("check", "random", "radio"):
        if required not in seen_actions:
            fail(f"нет действия {required}")

    lua = main_lua.read_text(encoding="utf-8")
    for needle in (
        "pcall(jarvis.fetch",
        "pcall(jarvis.timers.after",
        "jarvis.audio.play",
        "jarvis.audio.state",
        "jarvis.now",
        "jarvis.norm",
        "jarvis.urlencode",
        "api.deezer.com",
        "api.openverse.org",
        "archive.org/advancedsearch.php",
        "stream.radioparadise.com/mp3-128",
        "panel_action = panel_action",
        "command = command",
        "music = music",
        "volume = volume",
        "tools = tools",
        "music_search_online",
        "music_play_online",
        "music_radio_list",
        "--",
    ):
        if needle not in lua:
            fail(f"в main.lua нет {needle}")
    for direct in (
        "jarvis.fetch(", "jarvis.fetch_async(", "jarvis.plugins.call(",
        "jarvis.timers.after(", "jarvis.timers.cancel(",
    ):
        if direct in lua:
            fail(f"прямой вызов {direct} без pcall")
    for forbidden in (
        "os.execute", "io.open", "require(", "string.lower", "jarvis.say",
        "os.clock", "os.time", "pip", "piped",
    ):
        if forbidden in lua:
            fail(f"в main.lua не должно быть {forbidden}")
    if "jarvis.http" in lua:
        fail("используется несуществующий jarvis.http вместо jarvis.fetch")
    if "user:pass@" in lua or "http://" in lua:
        fail("в main.lua не должно быть HTTP-ссылок и учётных данных в URL")

    print("MANIFEST TESTS PASSED")
    print(f"id={pid} version={manifest['version']} min_core={min_core} permissions={permissions}")
    print(f"network_allow={rules}")


if __name__ == "__main__":
    main()
