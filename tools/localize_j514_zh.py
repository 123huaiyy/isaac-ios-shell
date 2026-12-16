#!/usr/bin/env python3
"""
localize_j514_zh.py -- Build complete Simplified Chinese localized archives for
Isaac: Repentance+ v1.9.7.20.J514:
  - work/v19720/localized_packs/afterbirthp.a
      Completes all missing <zh> entries in stringtable.sta & stringtable_pc.sta
      and fixes the single glyph missing from lanapixel.fnt ('咻' -> '嗖').
  - work/v19720/localized_packs/repentance_zh.a
      Keeps official Repentance hand-drawn Chinese art where compatible, drops
      stale pre-Rep+ ANM2s that broke new menus, completes Rep+ sprites on
      gamemenu.png, optionsmenu.png, optionsmenudark.png, optionsextra.png,
      statsmenu.png, and translates onlinemenu.png & online_lobby.png.
"""
from __future__ import annotations

import io
import os
import struct
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = Path(r"E:\IsaacIOS")
sys.path.insert(0, str(ROOT / "upstream" / "the-browsing-of-isaac" / "scripts" / "recomp" / "assets"))
import archive as isaac_arch  # noqa: E402

GAME_PACKED = Path(r"E:\IsaacGame\resources\packed")
OUT_DIR = ROOT / "work" / "v19720" / "localized_packs"
PREVIEW_DIR = OUT_DIR / "preview"

INK_DARK = (55, 44, 42, 255)      # #372c2a classic Isaac ink
INK_DARK_SOFT = (72, 58, 56, 255) # slightly softer for dark paper theme
INK_GRAY = (145, 134, 132, 255)   # disabled / section headers
PAPER_LIGHT = (224, 211, 211, 255)
PAPER_BUFF = (212, 198, 198, 255)

FONT_CANDIDATES = [
    r"C:\Windows\Fonts\msyhbd.ttc",
    r"C:\Windows\Fonts\simhei.ttf",
    r"C:\Windows\Fonts\simsun.ttc",
]

# ---------------------------------------------------------------------------
# Stringtable translations (all 183 empty + INPUT_EMOTE + 14 PC keys)
# ---------------------------------------------------------------------------

ZH_TRANS_MAIN: dict[str, str] = {
    # Default
    "INPUT_DESCRIPTIONS": "切换图鉴显示:",
    "INPUT_EMOTE": "表情:",
    "TRANSFORMATION_NECROMANCER": "死灵法师！",
    "DAILY_RUN_MOTHER_BONUS": "母亲奖励:",
    "DAILY_RUN_DELIRIUM_BONUS": "百变怪奖励:",
    "DAILY_RUN_BEAST_BONUS": "祸兽奖励:",
    "SAVE_DATA_CORRUPTED_HAS_BACKUP_LINE_2": "已损坏！",
    "SAVE_DATA_CORRUPTED_HAS_BACKUP_LINE_5": "使用该备份吗？",
    "SAVE_DATA_CORRUPTED_NO_BACKUP_LINE_2": "已损坏！",
    "SAVE_DATA_CORRUPTED_NO_BACKUP_LINE_5": "",
    "PROMPT_OK": "确定",
    "PROMPT_YES": "是",
    "PROMPT_NO": "否",
    "RESELECT_CONTROLLER_HEADER": "选择控制器！",
    "RESELECT_CONTROLLER_MESSAGE": "请按下你想使用的控制器上的任意按键",
    "PROMPT_CONTINUE": "继续",
    "PROMPT_EXIT": "退出",
    "ITEM_INFO_UNIDENTIFIED": "拾取一次该道具即可解锁图鉴",
    "ITEM_INFO_UNIDENTIFIED_PILL": "未知胶囊",
    "ITEM_INFO_UNIDENTIFIED_TAROT_CARD": "塔罗牌",
    "ITEM_INFO_UNIDENTIFIED_PLAYING_CARD": "扑克牌",
    "ITEM_INFO_UNIDENTIFIED_RUNE": "符文",
    "ITEM_INFO_UNIDENTIFIED_Card": "卡牌",
    "WASTED": "已阵亡",

    # Entities / SeedMenu / Stages
    "MOMS_GUTS": "妈妈的内脏",
    "SEED_80": "犯罪模式",
    "SPECIAL_ROOMS_NAME": "特殊房间",

    # Descriptions (Repentance+ built-in IID)
    "DESC_SPINDOWN_RESULT": "计骰降级为 ",
    "DESC_FLIP_RESULT": "翻面变为 ",

    # RunStatus
    "ROOM_MEGA_SATAN": "正在挑战超级撒旦",
    "ROOM_BOSS": "正在%s挑战头目",
    "ROOM_BOSS_SPECIFIC": "正在%2$s挑战%1$s",
    "ROOM_MINIBOSS": "正在%s挑战小头目",
    "ROOM_ARCADE": "正在%s的游乐厅游玩",
    "ROOM_DEVIL": "正在%s与恶魔交易",
    "ROOM_ANGEL": "正在%s向天使祈祷",
    "ROOM_BARREN": "正在%s的以撒房间",
    "ROOM_ISAACS": "正在%s的以撒房间",
    "ROOM_SHOP": "正在%s的商店购物",
    "ROOM_BLACK_MARKET": "正在%s的黑市购物",
    "ROOM_ERROR": "正在%s的错误房",
    "ROOM_BOSSRUSH": "正在挑战车轮战",
    "ROOM_CURSE": "正在%s的诅咒房",
    "ROOM_CHALLENGE": "正在%s挑战试炼房",
    "ROOM_DICE": "正在%s思考重随",
    "ROOM_LIBRARY": "正在%s阅读书籍",
    "ROOM_SACRIFICE": "正在%s的献祭房",
    "ROOM_TREASURE": "正在%s搜寻宝箱房",
    "ROOM_CHEST": "正在%s开启宝箱",
    "ROOM_SECRET": "在%s发现了隐藏房",
    "ROOM_SUPERSECRET": "在%s发现了超级隐藏房",
    "ROOM_DUNGEON": "正在%s的地下室探索",
    "ROOM_PLANETARIUM": "正在%s仰望星象房",
    "CHALLENGE_RUN": "正在挑战中探索%s",
    "CUSTOM_SEED": "正在自定义种子中探索%s",
    "NORMAL_RUN": "正在探索%s",
    "GREED_MODE_NORMAL": "正在探索%s",
    "GREED_MODE_FIGHTING": "正在%3$s战斗 第%1$d/%2$d波",
    "GREED_MODE_BOSS": "正在%s挑战头目",
    "GREED_MODE_DEVIL": "正在%s挑战恶魔波",
    "GREED_MODE_ULTRA_GREED": "正在挑战究极贪婪！",
    "WON_RUN": "已赢得本局游戏！",
    "ROOM_DOGMA": "正在挑战教条！",
    "ROOM_BEAST": "正在挑战祸兽！",
    "ROOM_RED": "正在%s的里世界",
    "ROOM_DEATH_CERTIFICATE": "我们曾住在这里...",
    "ROOM_LIL_PORTAL": "先把东西存起来",
    "ROOM_MEMBER_SHOP": "正在逛会员商店",
    "ROOM_GENESIS": "正在重塑一切",

    # Online
    "CONNECTING_TO_SERVER": "正在连接服务器",
    "GAME_STARTING_COUNTDOWN": "游戏即将开始... %d",
    "GAME_IN_PROGRESS": "游戏进行中",
    "CONFIRM_LEAVE_LOBBY": "确定要退出房间吗？",
    "ONLINE_VERSION_MISMATCH": "无法加入多人房间：游戏版本不一致。\\n（%s 与 %s）",
    "NO_ONLINE_FRIENDS": "暂无在线好友",
    "NO_FRIEND_LOBBIES": "未找到好友房间",
    "NO_PUBLIC_LOBBIES": "未找到公开房间",
    "NO_LOBBIES": "未找到房间",
    "IN_LOBBY": "房间大厅",
    "IN_DEATHMATCH": "死斗模式",
    "SEARCHING_FOR_LOBBIES": "正在搜索房间...",
    "NO_LOBBIES_FOUND": "未找到房间，是否创建一个？",
    "CREATING_LOBBY": "正在创建房间",
    "JOINING_LOBBY": "正在加入房间",
    "ERROR_NOT_CONNECTED": "未连接到网络",
    "ERROR_TIMED_OUT": "操作超时",
    "ERROR_ACCESS_DENIED": "访问被拒绝",
    "ERROR_LIMIT_REACHED": "操作次数已达上限",
    "ERROR_REQUEST_BLOCKED": "请求已被拦截",
    "ERROR_USER_BANNED": "你已被禁止执行该操作",
    "ERROR_LOBBY_DOESNT_EXIST": "房间不存在",
    "ERROR_LOBBY_FULL": "房间已满",
    "ERROR_UNKNOWN": "未知错误",
    "LOBBY_CREATE_FAILED": "创建房间失败",
    "LOBBY_JOIN_FAILED": "加入房间失败",
    "LOBBY_JOIN_DAILY_FAILED": "加入每日挑战房间失败",
    "LOBBY_JOIN_DAILY_DENIED": "你暂不符合参加每日挑战的条件",
    "LOBBY_JOIN_DAILY_IN_PROGRESS": "无法加入已开始的每日挑战",
    "LOBBY_JOIN_DAILY_CHECK": "正在验证每日挑战资格...",
    "LOBBY_JOIN_PASS_CHECK": "请输入房间密码",
    "LOBBY_JOIN_PASS_WRONG_PASS": "密码错误！",
    "LOBBY_KICKED": "你已被移出房间！",
    "MATCH_ENDED": "对局已结束！",
    "ONLY_FOUND_JOIN_IN_PROGRESS": "仅找到已开始的对局，你要创建新房间还是中途加入？",
    "CREATE_NEW_LOBBY": "创建新房间",
    "JOIN_LOBBY_IN_PROGRESS": "中途加入房间",
    "DEATHMATCH_WINNER": "%s 获得了胜利！",
    "DEATHMATCH_DRAW": "平局！",
    "DEATHMATCH_NAME": "死斗模式！",
    "ONLINE_QUICK_DESCRIPTOR": "立即匹配并加入当前可用的在线对局！",
    "ONLINE_PUBLIC_DESCRIPTOR": "浏览公开对局列表或创建你自己的房间！",
    "ONLINE_FRIEND_DESCRIPTOR": "创建房间并与好友一起在线联机！",
    "ONLINE_DAILY_DESCRIPTOR": "独自或组队参加每日排行挑战！",
    "ONLINE_OPTIONS_DESCRIPTOR": "调整联机与辅助选项！",
    "COOP_AWARD_GREEDY": "贪财鬼",
    "COOP_AWARD_GREEDY_DESC": "拾取了最多硬币",
    "COOP_AWARD_PRIDEFUL": "傲慢者",
    "COOP_AWARD_PRIDEFUL_DESC": "拾取了最少道具",
    "COOP_AWARD_LUSTFUL": "受虐狂",
    "COOP_AWARD_LUSTFUL_DESC": "承受了最多伤害",
    "COOP_AWARD_ENVIOUS": "嫉妒者",
    "COOP_AWARD_ENVIOUS_DESC": "死于献血机、乞丐或恶魔交易",
    "COOP_AWARD_MYSTIC": "神秘学者",
    "COOP_AWARD_MYSTIC_DESC": "使用了最多塔罗牌（至少5张）",
    "COOP_AWARD_PILL_POPPER": "药罐子",
    "COOP_AWARD_PILL_POPPER_DESC": "服用了最多胶囊（至少5颗）",
    "COOP_AWARD_HEARTLESS": "无情者",
    "COOP_AWARD_HEARTLESS_DESC": "未拾取任何红心",
    "COOP_AWARD_EXPRESSIVE": "表情帝",
    "COOP_AWARD_EXPRESSIVE_DESC": "发送了最多表情（至少10次）",
    "COOP_AWARD_ESCAPE_ARTIST": "逃脱大师",
    "COOP_AWARD_ESCAPE_ARTIST_DESC": "从挑战房、车轮战、错误房或诅咒房传出（至少2次）",
    "COOP_AWARD_DRESSED_UP": "百变达人",
    "COOP_AWARD_DRESSED_UP_DESC": "完成了最多次套装变身（至少2次）",
    "COOP_AWARD_GAMBLER": "大赌徒",
    "COOP_AWARD_GAMBLER_DESC": "在老虎机、抓娃娃机或三壳戏赌博最多（至少20次）",
    "COOP_AWARD_SAVIOR": "救世主",
    "COOP_AWARD_SAVIOR_DESC": "复活了最多队友（至少3次）",
    "COOP_AWARD_BIG_SPENDER": "挥金如土",
    "COOP_AWARD_BIG_SPENDER_DESC": "在商店消费了最多金币",
    "COOP_AWARD_JANITOR": "清洁工",
    "COOP_AWARD_JANITOR_DESC": "清除了最多大便与火焰（至少10个）",
    "COOP_AWARD_WRATHFUL": "狂怒者",
    "COOP_AWARD_WRATHFUL_DESC": "造成了最多伤害",
    "COOP_AWARD_RECKLESS": "鲁莽者",
    "COOP_AWARD_RECKLESS_DESC": "误伤队友最多次（至少3次）",
    "COOP_AWARD_SLOTHFUL": "怠惰者",
    "COOP_AWARD_SLOTHFUL_DESC": "击杀了最少怪物",
    "COOP_AWARD_GLUTTONOUS": "暴食者",
    "COOP_AWARD_GLUTTONOUS_DESC": "在队友血量远低于自己时抢走红心",
    "COOP_AWARD_EXPLORER": "探险家",
    "COOP_AWARD_EXPLORER_DESC": "开启了最多隐藏房（至少3间）",
    "COOP_AWARD_BIG_BOSS": "头目克星",
    "COOP_AWARD_BIG_BOSS_DESC": "完成了最多头目最后一击（至少5次）",
    "COOP_AWARD_ETERNAL": "永恒守护者",
    "COOP_AWARD_ETERNAL_DESC": "以幽灵宝宝的子弹击杀头目",
    "WAITING_FOR_PLAYERS": "等待其他玩家加入",
    "VOTE_COUNT_STRING": "%d / %d 票",
    "NO_CONNECTION_TO_HOST": "无法连接到主机游戏会话",
    "ONLINE_CHALLENGE_BLOCKED": "无法加入房间：你尚未解锁所选挑战。",
    "ONLINE_CONTENT_BLOCKED": "无法加入房间：你尚未解锁所需的游戏内容。",
    "ONLINE_USER_BANNED": "无法加入房间：你已被房主屏蔽。",
    "WAITING_TO_START": "等待游戏开始",
    "READY_UP_MINIGAME": "准备开始游戏！",
    "PRESS_A_MINIGAME": "按下     开始游玩！",
    "RUN_STARTING": "正在开始本局...",
    "RUN_STARTING_DAILY": "正在开始每日挑战...",
    "LOST_CONNECTION_TO_EOS": "与 Epic 在线服务断开连接",
    "CROSS_PLAY_POPUP_HEADER": "是否开启与其他平台的跨平台联机？",
    "CROSS_PLAY_POPUP_MESSAGE": "你也可以随时在联机选项菜单中更改此设置",
    "LINK_EPIC_POPUP_HEADER": "关联 Epic Games 账号？",
    "LINK_EPIC_POPUP_MESSAGE": "关联账号后即可邀请你的 Epic 好友一起联机",

    # SteamCloud
    "RESULT_DownloadSuccess": "已成功从 Steam 云端下载存档",
    "RESULT_UploadSuccess": "已成功将存档上传至 Steam 云端",
    "RESULT_Error_ResourceNotFound": "Steam 云端上不存在存档数据",
    "RESULT_Error_UrlNotFound": "找不到服务器资源",
    "RESULT_Error_NetworkBlocked": "服务器主动拦截了该请求",
    "RESULT_Error_ServiceUnavailable": "Steam 云服务当前不可用",
    "RESULT_Error_WriteFailed": "无法将下载的数据写入本地存储",
    "RESULT_Error_ReadFailed": "无法从本地存储读取数据",
    "STEAM_CLOUD_GAME_STATE_INCOMPATIBLE": "下载的进行中存档与当前《以撒的结合：忏悔+》版本不兼容，已忽略应用",
    "STEAM_CLOUD_GAME_STATE_CORRUPT": "下载的进行中存档已损坏，已忽略应用",
    "STEAM_CLOUD_RERUN_STATE_INCOMPATIBLE": "下载的续关存档与当前《以撒的结合：忏悔+》版本不兼容，已忽略应用",
    "STEAM_CLOUD_RERUN_STATE_CORRUPT": "下载的续关存档已损坏，已忽略应用",
}

ZH_TRANS_PC: dict[str, str] = {
    "ONLINE_MODS_NEEDS_RESTART": "联机模式下禁止使用模组；现已自动禁用模组，需要重启游戏以继续。",
    "ONLINE_MODS_BANNED": "联机模式下禁止使用模组，请先禁用所有模组并重启游戏。",
    "ONLINE_MODS_PERMABANNED": "联机模式下禁止使用模组，请禁用所有模组后重启游戏。",
    "UNRECOGNIZED_CONTROLLER_HEADER": "未识别的手柄！",
    "UNRECOGNIZED_CONTROLLER_MESSAGE": "请为已连接的手柄配置按键映射",
    "CONFIRM_EXIT_GAME": "你确定要让我死去吗？",
    "NOT_CONNECTED_TO_SERVER_STEAM": "连接失败！\\n\\n请确保网络畅通且 Steam 正在运行",
    "LOST_CONNECTION_TO_SERVER_STEAM": "与 Steam 断开连接",
    "NOT_CONNECTED_TO_SERVER_EPIC": "连接失败！\\n\\n请确保网络畅通且 Epic 启动器正在运行",
    "LOST_CONNECTION_TO_SERVER_EPIC": "与 Epic 在线服务断开连接",
    "NOT_CONNECTED_TO_SERVER_GOG": "连接失败！\\n\\n请确保网络畅通且 GOG Galaxy 正在运行",
    "LOST_CONNECTION_TO_SERVER_GOG": "与 GOG 断开连接",
    "AFTERBIRTH_DLC_NOT_INSTALLED": "游玩《以撒的结合：忏悔+》需要拥有并安装《以撒的结合：胎衣》。",
    "AFTERBIRTH_PLUS_DLC_NOT_INSTALLED": "游玩《以撒的结合：忏悔+》需要拥有并安装《以撒的结合：胎衣+》。",
    "REPENTANCE_DLC_NOT_INSTALLED": "游玩《以撒的结合：忏悔+》需要拥有并安装《以撒的结合：忏悔》。",
}


# ---------------------------------------------------------------------------
# Font & Stringtable helpers
# ---------------------------------------------------------------------------

def load_bmf_glyphs(fnt_bytes: bytes) -> set[int]:
    if fnt_bytes[:4] != b"BMF\x03":
        raise ValueError(f"Bad BMF header: {fnt_bytes[:4]!r}")
    pos = 4
    gids = set()
    while pos + 5 <= len(fnt_bytes):
        bid = fnt_bytes[pos]
        bsz = struct.unpack_from("<I", fnt_bytes, pos + 1)[0]
        blk = fnt_bytes[pos + 5 : pos + 5 + bsz]
        pos += 5 + bsz
        if bid == 4:
            for i in range(len(blk) // 20):
                gids.add(struct.unpack_from("<I", blk, i * 20)[0])
    return gids


def pick_font_path() -> str:
    probe_text = "在线联机本地多人仅心数大号微缩新版经典跨平台道具图鉴已准备返回"
    for p in FONT_CANDIDATES:
        if Path(p).exists():
            f = ImageFont.truetype(p, 16)
            if all((f.getmask(ch).getbbox() is not None) for ch in probe_text):
                return p
    raise FileNotFoundError(f"No full-CJK Chinese TTF/TTC font found in {FONT_CANDIDATES}")


def patch_stringtable(xml_bytes: bytes, trans_map: dict[str, str], glyph_ids: set[int], label: str) -> bytes:
    txt = xml_bytes.decode("utf-8")
    root = ET.fromstring(txt)
    filled = 0
    replaced_missing = 0
    missing_glyphs: set[str] = set()

    for cat in root.findall("category"):
        for key in cat.findall("key"):
            kname = key.attrib.get("name", "")
            strs = key.findall("string")
            if len(strs) < 4:
                continue
            zh_el = strs[3]
            en_text = strs[0].text or ""
            cur = zh_el.text or ""
            if kname in trans_map:
                new_val = trans_map[kname]
                if cur != new_val:
                    zh_el.text = new_val
                    filled += 1
            if zh_el.text and "咻" in zh_el.text:
                zh_el.text = zh_el.text.replace("咻", "嗖")
                replaced_missing += 1
            val = zh_el.text or ""
            if not val and en_text:
                raise AssertionError(f"{label}: still empty zh for key {kname!r} (en={en_text!r})")
            for ch in val:
                oc = ord(ch)
                if oc >= 0x80 and oc not in glyph_ids:
                    missing_glyphs.add(ch)

    if missing_glyphs:
        raise AssertionError(f"{label}: missing BMF glyphs {sorted(missing_glyphs)}")

    ET.indent(root, space="    ")
    out = b'<?xml version="1.0" encoding="UTF-8"?>\n' + ET.tostring(root, encoding="utf-8") + b"\n"
    # Verify round-trip XML parse
    ET.fromstring(out.decode("utf-8"))
    print(f"[sta] {label}: filled={filled}, missing_glyph_fixes={replaced_missing}, missing_glyphs=0")
    return out


# ---------------------------------------------------------------------------
# Ink sprite rendering helpers
# ---------------------------------------------------------------------------

def make_ink_stamp(text: str, box_w: int, box_h: int, max_size: int = 20,
                   color: tuple[int, int, int, int] = INK_DARK,
                   angle: float = -3.0, align: str = "left",
                   bold: bool = False, font_path: str | None = None) -> Image.Image:
    """Render clean, crisp dark marker-ink Chinese label sized to fit inside (box_w, box_h)."""
    fp = font_path or pick_font_path()
    chosen_im = None
    pad_x = 2
    for sz in range(min(max_size, box_h), 9, -1):
        font = ImageFont.truetype(fp, sz)
        probe = Image.new("L", (max(box_w * 2, 128), max(box_h * 2, 64)), 0)
        d = ImageDraw.Draw(probe)
        sw = 1 if (bold and sz >= 16) else 0
        d.text((16, 16), text, font=font, fill=255, stroke_width=sw, stroke_fill=255)
        bb = probe.getbbox()
        if not bb:
            continue
        gw, gh = bb[2] - bb[0], bb[3] - bb[1]
        glyph = probe.crop(bb)
        # Preserve clean anti-aliased inner counters while sharpening thin edges
        hard = glyph.point(lambda p: 255 if p >= 115 else (160 if p >= 70 else 0))
        rgba = Image.new("RGBA", (gw + 4, gh + 4), (0, 0, 0, 0))
        ink = Image.new("RGBA", (gw, gh), (color[0], color[1], color[2], 255))
        ink.putalpha(hard.point(lambda a: (a * color[3]) // 255))
        rgba.paste(ink, (2, 2), ink)
        if angle != 0.0:
            rgba = rgba.rotate(angle, resample=Image.Resampling.BILINEAR, expand=True)
        bb2 = rgba.getbbox()
        if not bb2:
            continue
        rgba = rgba.crop(bb2)
        if rgba.width <= box_w - pad_x and rgba.height <= box_h - 1:
            chosen_im = rgba
            break
    if chosen_im is None:
        font = ImageFont.truetype(fp, 10)
        probe = Image.new("L", (max(box_w * 2, 128), max(box_h * 2, 64)), 0)
        ImageDraw.Draw(probe).text((8, 8), text, font=font, fill=255)
        bb = probe.getbbox()
        glyph = probe.crop(bb)
        rgba = Image.new("RGBA", glyph.size, (color[0], color[1], color[2], 255))
        rgba.putalpha(glyph.point(lambda p: 255 if p >= 90 else 0))
        if rgba.width > box_w - 2 or rgba.height > box_h:
            rgba = rgba.resize((max(1, min(rgba.width, box_w - 2)), max(1, min(rgba.height, box_h))),
                               Image.Resampling.NEAREST)
        chosen_im = rgba

    canvas = Image.new("RGBA", (box_w, box_h), (0, 0, 0, 0))
    if align == "center":
        ox = max(0, (box_w - chosen_im.width) // 2)
    elif align == "right":
        ox = max(0, box_w - chosen_im.width - 1)
    else:
        ox = 2 if box_w >= chosen_im.width + 4 else max(0, (box_w - chosen_im.width) // 2)
    oy = max(0, (box_h - chosen_im.height) // 2)
    canvas.paste(chosen_im, (ox, oy), chosen_im)
    return canvas


def erase_ink_only(im: Image.Image, box: tuple[int, int, int, int], fill: tuple[int, int, int, int]) -> None:
    """Erase only dark text ink pixels inside `box` while preserving lighter paper borders & texture."""
    px = im.load()
    x0, y0, x1, y1 = box
    for y in range(max(0, y0), min(im.height, y1)):
        for x in range(max(0, x0), min(im.width, x1)):
            r, g, b, a = px[x, y]
            if a > 32 and r < 175 and g < 175 and b < 175:
                px[x, y] = fill


def clear_rect(im: Image.Image, box: tuple[int, int, int, int], fill=(0, 0, 0, 0)) -> None:
    d = ImageDraw.Draw(im)
    d.rectangle([box[0], box[1], box[2] - 1, box[3] - 1], fill=fill)


def stamp_in_rect(im: Image.Image, text: str, rect: tuple[int, int, int, int],
                  clear: bool = True, fill=(0, 0, 0, 0), **kwargs) -> None:
    x0, y0, x1, y1 = rect
    if clear:
        clear_rect(im, rect, fill=fill)
    stamp = make_ink_stamp(text, x1 - x0, y1 - y0, **kwargs)
    im.paste(stamp, (x0, y0), stamp)


def png_bytes(im: Image.Image) -> bytes:
    buf = io.BytesIO()
    im.save(buf, format="PNG", optimize=True)
    return buf.getvalue()


def build_gamemenu_png(zh_raw: bytes, fp: str) -> bytes:
    im = Image.open(io.BytesIO(zh_raw)).convert("RGBA")
    # Layer 3 (Online): crop=(160, 384, 128, 32) -> abp bbox (145, 387, 263, 413)
    # Wait: gamemenu.anm2 crop is x=160..288, y=384..416; leave x=160..280 safe from col1 (x=32..160)!
    stamp_in_rect(im, "在线联机", (162, 384, 286, 418), clear=True,
                  max_size=24, angle=-5.0, align="center", font_path=fp)
    # Multiplayer item right below Online (abp bbox (169, 432, 277, 464)):
    stamp_in_rect(im, "本地多人", (162, 428, 286, 470), clear=True,
                  max_size=24, angle=-5.0, align="center", font_path=fp)
    return png_bytes(im)


def build_optionsmenu_png(zh_raw: bytes, dark: bool, fp: str) -> bytes:
    im = Image.open(io.BytesIO(zh_raw)).convert("RGBA")
    ink = (42, 34, 33, 255) if dark else INK_DARK
    # Only paint the missing Rep+ options in exact non-overlapping ANM2 crops!
    # 1. MultiplayerHUD HEARTS ONLY: crop=(100, 280, 80, 20)
    stamp_in_rect(im, "仅心数", (100, 280, 178, 299), clear=True,
                  max_size=14, angle=-2.0, align="center", font_path=fp, color=ink)
    # 2. Popups BIG: crop=(80, 360, 40, 20) -- keep x<124 so (128,360) 手柄振动 stays untouched!
    stamp_in_rect(im, "大号", (80, 360, 122, 379), clear=True,
                  max_size=14, angle=-2.0, align="center", font_path=fp, color=ink)
    # 3. Popups SMALL: crop=(80, 380, 60, 20)
    stamp_in_rect(im, "微缩", (80, 380, 138, 399), clear=True,
                  max_size=14, angle=-2.0, align="center", font_path=fp, color=ink)
    # 4. JacobEsauControl BETTER: crop=(80, 440, 40, 20) -- keep x<119 so (120,440) 简体中文 stays untouched!
    stamp_in_rect(im, "新版", (80, 440, 118, 459), clear=True,
                  max_size=13, angle=-2.0, align="center", font_path=fp, color=ink)
    # 5. JacobEsauControl CLASSIC: crop=(60, 460, 60, 20)
    stamp_in_rect(im, "经典", (60, 460, 118, 479), clear=True,
                  max_size=14, angle=-2.0, align="center", font_path=fp, color=ink)
    return png_bytes(im)


def build_optionsextra_png(abp_raw: bytes, zh_raw: bytes, fp: str) -> bytes:
    # Start with abp 256x320 canvas so bottom row + Player Colors paint blobs are exact!
    im = Image.open(io.BytesIO(abp_raw)).convert("RGBA")
    zh = Image.open(io.BytesIO(zh_raw)).convert("RGBA")
    # Preserve existing hand-drawn Chinese sprites from zh (rows y=0..192, left column only!)
    zh_patches = [
        (0, 0, 180, 32),    # 更换手柄 (ChangeController)
        (0, 32, 112, 64),   # 属性界面 (FoundHUD)
        (0, 64, 128, 96),   # 蓄力条 (ChargeBars)
        (0, 96, 128, 128),  # 子弹可见度 (BulletVisibility)
        (0, 128, 128, 160), # 高 正常 (High Normal)
        (0, 160, 96, 192),  # 调试界面 (Console)
    ]
    for box in zh_patches:
        clear_rect(im, box)
        part = zh.crop(box)
        im.paste(part, (box[0], box[1]), part)

    # Render all Repentance+ / untranslated Option Name 2 sprites inside exact ANM2 crops
    items = [
        ("锁定方向",       (0, 192, 80, 224),   17, -3.0),  # AimLock
        ("触屏模式",       (0, 224, 126, 256),  18, -3.0),  # TouchMode
        ("输入延迟",       (0, 256, 126, 288),  18, -3.0),  # InputDelay
        ("跨平台联机",     (0, 288, 126, 320),  17, -3.0),  # Crossplay
        ("多人界面",       (112, 32, 244, 64),  17, -3.0),  # MultiplayerHUD
        ("主播模式",       (128, 64, 244, 80),  13, -2.0),  # StreamerMode
        ("启用聊天",       (128, 80, 244, 96),  13, -2.0),  # EnableChat
        ("玩家名称",       (128, 96, 252, 128), 16, -2.0),  # Player Names
        ("玩家音效",       (128, 128, 228, 144),13, -2.0),  # PlayerSound
        ("玩家透明度",     (128, 144, 244, 160),13, -2.0),  # PlayerOpacity
        ("雅各与以扫控制", (96, 160, 244, 192), 15, -2.0),  # JacobEsauControl
        ("玩家颜色",       (82, 192, 212, 224), 17, -3.0),  # PlayerColors
        ("内置道具图鉴",   (128, 256, 255, 288),17, -3.0),  # ItemDescriptions
        ("关联Epic账号",   (128, 288, 255, 320),17, -3.0),  # Epic Account Link
    ]
    for label, rect, msz, ang in items:
        stamp_in_rect(im, label, rect, clear=True, max_size=msz, angle=ang, align="center", font_path=fp)
    return png_bytes(im)


def build_statsmenu_png(zh_raw: bytes, fp: str) -> bytes:
    im = Image.open(io.BytesIO(zh_raw)).convert("RGBA")
    # Missing vertical ONLINE tab in crop=(224, 128, 32, 96) -> box (220, 128, 256, 224)
    clear_rect(im, (218, 126, 256, 224))
    # Draw stacked vertical '在' / '线' matching 最佳 / 怪物图鉴 ink thickness!
    stamp_in_rect(im, "在", (222, 140, 254, 174), clear=False, max_size=22, angle=-4.0, align="center", font_path=fp)
    stamp_in_rect(im, "线", (222, 174, 254, 208), clear=False, max_size=22, angle=-4.0, align="center", font_path=fp)
    return png_bytes(im)


def build_onlinemenu_png(abp_raw: bytes, fp: str) -> bytes:
    im = Image.open(io.BytesIO(abp_raw)).convert("RGBA")
    # Preserve papers, sketches, ESC icon! Erase & replace ONLY the 7 text sprites:
    entries = [
        ("快速匹配",  (208, 0, 352, 32),   22, -4.0, INK_DARK, "left"),
        ("公开房间",  (208, 32, 352, 64),  22, -4.0, INK_DARK, "left"),
        ("好友房间",  (208, 64, 352, 96),  22, -4.0, INK_DARK, "left"),
        ("每日挑战",  (208, 96, 336, 128), 22, -4.0, INK_DARK, "left"),
        ("联机选项",  (208, 128, 320, 160),22, -4.0, INK_DARK, "left"),
        ("在线联机！",(0, 388, 160, 434),  24, -2.0, INK_DARK, "center"),
    ]
    for label, rect, msz, ang, col, al in entries:
        stamp_in_rect(im, label, rect, clear=True, max_size=msz, angle=ang, color=col, align=al, font_path=fp)

    # Layer 16 BACK note paper at (160, 384, 224, 448): erase only dark BACK ink, keeping paper border intact
    paper_col = im.getpixel((192, 428))
    erase_ink_only(im, (171, 391, 217, 421), paper_col)
    stamp_in_rect(im, "返回", (169, 393, 217, 421), clear=False,
                  max_size=16, angle=5.0, color=INK_DARK, align="center", font_path=fp)
    return png_bytes(im)


def build_online_lobby_png(abp_raw: bytes, fp: str) -> bytes:
    im = Image.open(io.BytesIO(abp_raw)).convert("RGBA")
    # Clear & replace ONLY English text regions while preserving ALL icons (TAB/ESC/E/Q/CTRL,
    # lock, completion marks, blood splatter, cards, signal bars).
    clear_alpha = [
        ("准备",       (312, 6, 388, 26),   15, -1.0, INK_DARK, "center"),  # TO READY (preserve large & small TAB)
        ("邀请！",     (312, 82, 386, 122), 18, -2.0, INK_DARK, "center"),  # TO INVITE!
        ("我！",       (162, 207, 191, 227),12, -4.0, INK_DARK, "center"),  # ME! (preserve pointing arrow)
        ("已准备！",   (196, 240, 260, 256),12, 0.0,  (110, 18, 18, 255), "left"),  # READY!
        ("显示密码",   (368, 242, 442, 272),13, -1.0, INK_DARK, "center"),  # SHOW PASSWORD
        ("游戏开始中",(192, 224, 336, 240),12, 0.0,  INK_DARK, "center"),  # GAME STARTING IN...
        ("好友",       (416, 80, 464, 96),  11, 0.0,  INK_DARK, "center"),  # FRIEND
        ("资料",       (416, 95, 464, 111), 11, 0.0,  INK_DARK, "center"),  # PROFILE
        ("踢出",       (416, 110, 464, 125),11, 0.0,  INK_DARK, "center"),  # KICK
        ("屏蔽",       (416, 124, 464, 141),11, 0.0,  INK_DARK, "center"),  # BLOCK
        ("最佳:",      (286, 128, 322, 144),11, 0.0,  INK_DARK, "center"),  # BEST
        ("连胜:",      (322, 128, 380, 144),11, 0.0,  INK_DARK, "center"),  # STREAK:
        # Mode / Seed / Tag (row y=144..160)
        ("模式:",      (192, 144, 254, 160),12, 0.0,  INK_DARK, "left"),
        ("种子:",      (256, 144, 304, 160),12, 0.0,  INK_DARK, "left"),
        ("标签:",      (320, 144, 382, 160),12, 0.0,  INK_DARK, "left"),
        ("无",         (384, 144, 432, 160),12, 0.0,  INK_DARK, "center"),  # NONE
        # Mode options + Tag options
        ("普通",       (192, 160, 270, 176),12, 0.0,  INK_DARK, "left"),    # NORMAL
        ("困难",       (272, 160, 324, 176),12, 0.0,  INK_DARK, "left"),    # HARD
        ("休闲",       (336, 160, 416, 176),12, 0.0,  INK_DARK, "left"),    # CASUAL
        ("贪婪",       (192, 176, 256, 192),12, 0.0,  INK_DARK, "left"),    # GREED
        ("超级贪婪",   (256, 176, 336, 192),12, 0.0,  INK_DARK, "left"),    # GREEDIER
        ("全搜刮",     (336, 176, 432, 192),12, 0.0,  INK_DARK, "left"),    # MIN/MAX
        ("挑战:",      (192, 192, 304, 208),12, 0.0,  INK_DARK, "left"),    # CHALLENGE:
        ("成就向",     (336, 192, 432, 208),12, 0.0,  INK_DARK, "left"),    # ACHIEVEMENTS
        ("每日挑战",   (190, 208, 286, 224),12, 0.0,  INK_DARK, "left"),    # DAILY RUN
        ("速通向",     (336, 208, 432, 224),12, 0.0,  INK_DARK, "left"),    # SPEED RUN
        ("连胜向",     (336, 224, 432, 240),12, 0.0,  INK_DARK, "left"),    # STREAKING
    ]
    for label, rect, msz, ang, col, al in clear_alpha:
        stamp_in_rect(im, label, rect, clear=True, max_size=msz, angle=ang, color=col, align=al, font_path=fp)

    # READY! / TO UNREADY banner (on white inside red blood border crop (192, 256, 176, 48))
    stamp_in_rect(im, "已准备！", (245, 263, 339, 286), clear=True,
                  max_size=18, angle=-2.0, color=INK_DARK, align="center", font_path=fp)
    stamp_in_rect(im, "再次按键取消", (244, 286, 340, 302), clear=True,
                  max_size=10, angle=0.0, color=INK_DARK, align="center", font_path=fp)

    # Menu_background3 paper card at (272, 304, 448, 368): erase only ink so paper texture/edges remain intact
    card_col = im.getpixel((355, 320))
    erase_ink_only(im, (279, 311, 358, 360), card_col)
    stamp_in_rect(im, "连胜:", (280, 314, 346, 334), clear=False,
                  max_size=14, angle=-2.0, color=INK_DARK, align="left", font_path=fp)
    stamp_in_rect(im, "最佳:", (280, 336, 346, 356), clear=False,
                  max_size=14, angle=-2.0, color=INK_DARK, align="left", font_path=fp)

    # BACK sticky note at (208, 428, 272, 484): erase only dark BACK ink inside note boundary
    note_col = im.getpixel((240, 468))
    erase_ink_only(im, (217, 431, 260, 466), note_col)
    stamp_in_rect(im, "返回", (215, 435, 263, 468), clear=False,
                  max_size=16, angle=-4.0, color=INK_DARK, align="center", font_path=fp)
    return png_bytes(im)


def main() -> int:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    PREVIEW_DIR.mkdir(parents=True, exist_ok=True)
    fp = pick_font_path()
    print(f"[font] Using {fp}")

    abp_src = GAME_PACKED / "afterbirthp.a"
    zh_src = GAME_PACKED / "repentance_zh.a"
    abp = isaac_arch.Archive(str(abp_src))
    zh = isaac_arch.Archive(str(zh_src))

    # 1. Load lanapixel.fnt glyph set and patch stringtable.sta + stringtable_pc.sta
    e_fnt = abp.find("resources/font/cjk/lanapixel.fnt")
    glyph_ids = load_bmf_glyphs(abp.decode(e_fnt))
    print(f"[font] lanapixel.fnt loaded: {len(glyph_ids)} glyphs")

    e_sta = abp.find("resources/stringtable.sta")
    e_stapc = abp.find("resources/stringtable_pc.sta")
    new_sta = patch_stringtable(abp.decode(e_sta), ZH_TRANS_MAIN, glyph_ids, "stringtable.sta")
    new_stapc = patch_stringtable(abp.decode(e_stapc), ZH_TRANS_PC, glyph_ids, "stringtable_pc.sta")

    abp_repl = {e_sta.key: new_sta, e_stapc.key: new_stapc}
    abp_items = []
    for e in abp.entries:
        if e.key in abp_repl:
            abp_items.append({"h1": e.h1, "h2": e.h2, "data": abp_repl[e.key]})
        else:
            abp_items.append({"h1": e.h1, "h2": e.h2, "src": abp, "entry": e})

    out_abp = OUT_DIR / "afterbirthp.a"
    if "--zh-only" in sys.argv and out_abp.exists():
        print(f"[skip] Reusing existing {out_abp}")
    else:
        print(f"[pack] Writing {out_abp} ({len(abp_items)} entries, ver={abp.version})...")
        isaac_arch.write_archive(str(out_abp), abp.version, abp_items)

        # Verify patched entries in out_abp
        with isaac_arch.Archive(str(out_abp)) as chk:
            for path in ("resources/stringtable.sta", "resources/stringtable_pc.sta"):
                ent = chk.find(path)
                ok, _ = chk.verify(ent)
                if not ok:
                    raise AssertionError(f"Checksum verify failed for {path} in {out_abp}")
        print(f"[OK] Verified {out_abp} stringtables!")

    # 2. Extract needed base assets for Chinese menu sprite regeneration
    def zh_get(rel: str) -> bytes:
        k = isaac_arch.key_of("resources.zh/" + rel)
        e = zh.by_key.get(k)
        if e is None:
            raise KeyError(f"Missing resources.zh/{rel} in repentance_zh.a")
        return zh.decode(e)

    def abp_get(rel: str) -> bytes:
        e = abp.find("resources/" + rel)
        if e is None:
            raise KeyError(f"Missing resources/{rel} in afterbirthp.a")
        return abp.decode(e)

    # Stale ANM2 files in repentance_zh.a that must be removed so Rep+ ANM2s take effect cleanly
    stale_zh_keys = {
        isaac_arch.key_of("resources.zh/" + p)
        for p in (
            "gfx/ui/main menu/gamemenu.anm2",
            "gfx/ui/main menu/optionsmenu.anm2",
            "gfx/ui/main menu/charactermenu.anm2",
            "gfx/ui/main menu/keyconfigmenu.anm2",
        )
    }

    gen_pngs: dict[str, bytes] = {
        "gfx/ui/main menu/gamemenu.png":        build_gamemenu_png(zh_get("gfx/ui/main menu/gamemenu.png"), fp),
        "gfx/ui/main menu/optionsmenu.png":     build_optionsmenu_png(zh_get("gfx/ui/main menu/optionsmenu.png"), False, fp),
        "gfx/ui/main menu/optionsmenudark.png": build_optionsmenu_png(zh_get("gfx/ui/main menu/optionsmenudark.png"), True, fp),
        "gfx/ui/main menu/optionsextra.png":    build_optionsextra_png(
            abp_get("gfx/ui/main menu/optionsextra.png"), zh_get("gfx/ui/main menu/optionsextra.png"), fp),
        "gfx/ui/main menu/statsmenu.png":       build_statsmenu_png(zh_get("gfx/ui/main menu/statsmenu.png"), fp),
        "gfx/ui/main menu/onlinemenu.png":      build_onlinemenu_png(abp_get("gfx/ui/main menu/onlinemenu.png"), fp),
        "gfx/ui/main menu/online_lobby.png":    build_online_lobby_png(abp_get("gfx/ui/main menu/online_lobby.png"), fp),
    }
    for rel, data in gen_pngs.items():
        (PREVIEW_DIR / Path(rel).name).write_bytes(data)

    zh_repl: dict[tuple[int, int], tuple[int, int, bytes]] = {}
    for rel, data in gen_pngs.items():
        h1, h2 = isaac_arch.key_of("resources.zh/" + rel)
        zh_repl[(h1, h2)] = (h1, h2, data)

    zh_items = []
    seen_keys = set()
    for e in zh.entries:
        if e.key in stale_zh_keys:
            continue
        seen_keys.add(e.key)
        if e.key in zh_repl:
            _, _, data = zh_repl[e.key]
            zh_items.append({"h1": e.h1, "h2": e.h2, "data": data})
        else:
            zh_items.append({"h1": e.h1, "h2": e.h2, "src": zh, "entry": e})
    for k, (h1, h2, data) in sorted(zh_repl.items()):
        if k not in seen_keys:
            zh_items.append({"h1": h1, "h2": h2, "data": data})
    zh_items.sort(key=lambda item: (item["h1"], item["h2"]))

    out_zh = OUT_DIR / "repentance_zh.a"
    print(f"[pack] Writing {out_zh} ({len(zh_items)} entries, ver={zh.version})...")
    isaac_arch.write_archive(str(out_zh), zh.version, zh_items)

    with isaac_arch.Archive(str(out_zh)) as chk:
        for rel in gen_pngs:
            k = isaac_arch.key_of("resources.zh/" + rel)
            ent = chk.by_key.get(k)
            if ent is None:
                raise AssertionError(f"Missing newly added entry resources.zh/{rel} in {out_zh}")
            ok, _ = chk.verify(ent)
            if not ok:
                raise AssertionError(f"Checksum verify failed for resources.zh/{rel} in {out_zh}")
    print(f"[OK] Verified all {len(gen_pngs)} localized menu PNGs in {out_zh}!")
    abp.close()
    zh.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
