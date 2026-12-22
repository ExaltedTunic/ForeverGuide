# License and data sources

Copyright (C) 2026 ExaltedTunic

ForeverGuide is free software. You can redistribute and modify the original code and artwork under the GNU General Public License as published by the Free Software Foundation, version 3 or any later version. See [LICENSE](LICENSE) for the full terms. It is provided without warranty, including the implied warranties of merchantability or fitness for a particular purpose.

## Bundled dependency

[dkjson 2.5](tools/dkjson.lua) is copyright 2010-2014 David Heiko Kolf and distributed under the MIT license. Its copyright and permission notice are included in that file.

## Data for local builds

The project license covers ForeverGuide's original work. Third-party data retains its own terms. Generated Lua tables and installable ZIP files incorporate that data. Check the applicable rights before distributing them.

- The builder reads [QuestieDB Forever 1.1.14](https://github.com/Questie/QuestieDB/releases/tag/v1.1.14). Its [license at the pinned revision](https://github.com/Questie/QuestieDB/blob/1fe38c78a2b4cebe09f8d8a0e50181f0d59681b3/LICENSE.md) discusses historical contributions with uncertain permissions. The archive, extracted database and generated tables are excluded. Quest reward scaling follows the CMaNGOS formula checked against Questie's getAdjustedXP.
- Optional map and flight pricing use [Wago DB2 exports](https://wago.tools/db2), either downloaded on request or imported locally. An additional local flight network can override the inferred links. Optional reward and pet inputs may involve WarcraftDB, Petopia Forever, ForeverDB and TrueshotLodge. Obtain permission and follow each provider's license and attribution terms separately.
- The optional [Polestar crossing input](https://github.com/fitzforge/polestar/blob/ddfb4abe8da121bf2ba9745aea4acf49d6320c26/data/crossings.json) draws on Carbonite ZoneConnections, Polestar navigation and player recordings. No crossing dataset or Polestar code is bundled.
- Optional 3D routing uses [Polestar Nav 0.5.1](https://github.com/Polestar-Guides/polestar/tree/79cbcf04f8bce5496ad9e2faecb8aca1255f2cab/addon/Polestar_Nav), copyright the Polestar authors and Cillian Berragan (Shortest Path Forever), GPL-3.0-or-later. The format-6 maps use [Swiftpath](https://github.com/Sefurio/swiftpath-opensource) geometry by Sefu / Joey, copyright 2026 Joey, GPL-3.0. See [upstream notices](https://github.com/Polestar-Guides/polestar/blob/v0.5.1/THIRD_PARTY.md) and [credits](https://github.com/Polestar-Guides/polestar/blob/v0.5.1/addon/Polestar_Nav/CREDITS.md). The optional local build changes addon and global names and removes the dependency on the main Polestar addon. The navigation ZIP retains the licenses, credits, provenance and modification notice. Preserve those notices and supply corresponding source, including the relevant build tools and inputs, if redistributing GPL components. Polestar's guide-pack exception does not cover navigation.
- The repository includes no commercial leveling guides, client data exports or gameplay recordings.

ForeverGuide is an independent addon. Game names and trademarks belong to their respective owners.

## Routing research and offline tools

The questions behind the return-trip audit were inspired by the Polestar authors’ public [Forge assessment](https://github.com/Polestar-Guides/polestar/blob/709fbc1109aa3d224e16b5b5cb9da224eff385e3/docs/forge/judge.md) and [routing notes](https://github.com/Polestar-Guides/polestar/blob/709fbc1109aa3d224e16b5b5cb9da224eff385e3/docs/forge/routes.md). [ChronoRoute](https://github.com/kreptafire/ChronoRoute) was a research reference for bounded route search. ForeverGuide implements its own analysis, scoring and tests against its own quest and travel interfaces. No upstream planner implementation or guide order is included.

The optional local visit solver imports [Google OR-Tools](https://github.com/google/or-tools/blob/v9.14/LICENSE), available separately under Apache 2.0. The addon and its builder do not require it.
