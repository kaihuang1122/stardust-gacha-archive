# Third-party notices

## HoYo.Gacha metadata

`local/metadata/item-index.json` (ID, category, rarity and name for all three games, and name to ID for Genshin Impact) is a compact index generated from HoYo.Gacha's `GachaMetadata.json`. The same applies to the index files that are published as `data-…` releases and downloaded by the program.

- Project: https://github.com/lgou2w/HoYo.Gacha
- Metadata updater: https://hoyo-gacha-v1.lgou2w.com/GachaMetadata/v2/index.json
- Data used: the version of an index is the date it was generated, and its `source` entry holds the SHA-1 of the original file.
- HoYo.Gacha project license: MIT OR Apache-2.0. The included extraction and attribution use the MIT notice below; this does not relicense game names or other HoYoverse content.
- Copyright (c) 2022 - Present The lgou2w <lgou2w@hotmail.com>

The selected MIT license text is included at `local/metadata/HoYo.Gacha-LICENSE-MIT.txt`.

## Game icons

`app/assets/hk4e.png`, `app/assets/hkrpg.png` and `app/assets/nap.png` are the official icons of Genshin Impact, Honkai: Star Rail and Zenless Zone Zero, taken unchanged from HoYoPlay, the official launcher. They only show which game a record belongs to. They are copyright and trademarks of miHoYo/HoYoverse and are not covered by the license of this project.

## Item pictures

`local/metadata/item-images.zip` holds one small picture for each character, weapon, light cone, W-engine and Bangboo, and so do the `data-…` releases that the program downloads. They only show which item a record is about. All of them are artwork from the games: copyright of miHoYo/HoYoverse, and not covered by the license of this project. `local/metadata/item-images.json` lists the source that each picture was taken from:

- A: HoYo.Gacha, https://github.com/lgou2w/HoYo.Gacha
- B: Project Yatta, https://gi.yatta.moe and https://sr.yatta.moe
- C: the official character planning tools of HoYoLAB, https://act.hoyolab.com
- D: the official HoYoWiki, https://wiki.hoyolab.com
- E: Enka.Network, https://enka.network

## UIGF-API

Before an index is published, `build/update-item-index.mjs` compares its Genshin Impact IDs with the UIGF-API dictionary at `https://api.uigf.org/dict/genshin/all.json`. The dictionary itself is not part of this package, and the program does not download it.

- Project: https://github.com/UIGF-org/UIGF-API
- License: MIT

Game content, names, and related assets remain copyright of miHoYo/HoYoverse and their respective rights holders. StarDust Archive and HoYo.Gacha are unofficial community tools.
