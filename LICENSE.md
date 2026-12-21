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
- The repository includes no commercial leveling guides, client data exports or gameplay recordings.

ForeverGuide is an independent addon. Game names and trademarks belong to their respective owners.
