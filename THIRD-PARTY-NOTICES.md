# Third-party notices

## HoYo.Gacha metadata

`local/metadata/genshin-item-map.json` (name to ID, Genshin Impact) and `local/metadata/item-details.json` (ID to name, category and rarity, all three games) are compact, generated indexes derived from HoYo.Gacha's `tauri/src/assets/GachaMetadata.json`. The web page embeds the second one.

- Project: https://github.com/lgou2w/HoYo.Gacha
- Metadata updater: https://hoyo-gacha-v1.lgou2w.com/GachaMetadata/v2/index.json
- Pinned data SHA-1: `f19a58317b02c78ebc719d80293298ee20632fa2`
- Retrieved and verified: 2026-12-24
- HoYo.Gacha project license: MIT OR Apache-2.0. The included extraction and attribution use the MIT notice below; this does not relicense game names or other HoYoverse content.
- Copyright (c) 2022 - Present The lgou2w <lgou2w@hotmail.com>

The selected MIT license text is included at `local/metadata/HoYo.Gacha-LICENSE-MIT.txt`.

## UIGF-API

The bundled Genshin Impact index was cross-checked with the UIGF-API dictionary, and the button for updating the item index downloads that dictionary from `https://api.uigf.org/dict/genshin/all.json`. The dictionary itself is not part of this package.

- Project: https://github.com/UIGF-org/UIGF-API
- License: MIT

Game content, names, and related assets remain copyright of miHoYo/HoYoverse and their respective rights holders. StarDust Archive and HoYo.Gacha are unofficial community tools.
