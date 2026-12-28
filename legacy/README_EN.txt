S.T.A.L.K.E.R. 2 — MOD MANAGER  v1.3.1
=====================================

A simple mod manager for S.T.A.L.K.E.R. 2 that works with the game right
in its folder on disk. You do NOT need Steam, GOG Galaxy, Vortex, a Nexus
account or an internet connection. It downloads nothing and sends nothing.

Works on Windows 10 and 11 (it uses the PowerShell that comes with
Windows, nothing else to install).

Language: English and Russian. The RU / EN switch is at the top of the
window, next to the "Add mod" button.


GETTING STARTED
---------------
1. Unpack the STALKER2_ModManager folder anywhere (for example, to the
   desktop or into the game folder).
2. Run Start_ModManager.bat.
3. The manager searches all drives for the game. If it cannot find it,
   click "Choose game folder" and pick Stalker2.exe in the game folder.

If a blue "Windows protected your PC" window appears, click "More info" →
"Run anyway". This is the usual warning for files downloaded from the
internet.


WHAT IT DOES
------------
• Shows every installed mod in one list, including the ones you put in
  by hand earlier. No need to dig through folders.

• TURNS MODS ON AND OFF with a switch WITHOUT deleting them. A disabled
  mod stays where it is; ".disabled" is simply added to its file names,
  so the game does not see them. Enabling restores everything.
  Space toggles the selected mod.
  The "PARTLY OFF" tag means that not all files of the mod are
  enabled (usually half of it was disabled by hand), so the mod most
  likely does not work fully. The switch enables everything.

• A MOD MADE OF SEVERAL FILES = ONE ENTRY. Parts of one mod are shown
  together: .pak + .ucas + .utoc, a "folder" mod with everything inside
  it, …-NewContent and …-OverrideContent parts (like Hybrid Russian
  Voiceover or Point Of No Return). If mods have almost the same names
  and their files appeared in the game folder at the same time (for
  example "WRP Vanilla Plus Curves Override" and "WRP Vanilla Plus Fov
  Manager" from one archive), the manager offers to merge them into
  one — tick what to merge. Mods by the same author downloaded on
  different days are not offered. You can look for similar pairs
  yourself: "More" → "Find parts of the same mod…". To merge any mods:
  select them (Ctrl+click) → "Merge into one mod". To split back — the
  "Split into parts" button at the bottom of the mod card; parts of one
  mod (NewContent + OverrideContent) stay together.
  Whatever you split or decline to merge is remembered: the manager
  will not glue it back or suggest it again, even after a restart.

• Shows WHAT A MOD CHANGES. The manager looks inside .pak / .utoc and,
  from the file paths, writes "Changes: weapons, trading, loot…" and
  which game settings it edits (for example WeaponPrototypes,
  TradePrototypes). You can add your own description and notes — they
  are saved.

• Shows WHICH FILES a mod consists of and where they are
  (the "FOLDER" button opens them in Explorer).

• Finds REAL CONFLICTS: if two mods change the same game file, only one
  of them works. The manager tells you which one wins, and the "Make
  this mod the main one" button changes the load order.
  The red "CONFLICT" tag is on the mod whose changes are overridden.
  The grey "OVERRIDES" tag is on the mod that wins.

• INSTALLS mods: just drag an archive (.zip / .7z / .rar), a folder or
  .pak files into the window — or click "Add mod" and choose "Archive or
  mod files" or "Mod folder". If you pick several files from one folder
  at once (.pak + .ucas + .utoc), that counts as ONE mod. The manager
  puts everything in place:
    .pak / .utoc / .ucas  →  Stalker2\Content\Paks\~mods
    UE4SS scripts         →  Stalker2\Binaries\Win64\ue4ss\Mods
    .asi plugins          →  Stalker2\Binaries\Win64
    "folder" mods         →  into ~mods as a whole (e.g. ~mods\SurvivalHUD\…),
                             as if you had copied the folder by hand
  A "folder" mod (SurvivalHUD and the like: Windows\NewContent and
  Windows\OverrideContent inside) is installed WHOLE and without any
  questions — exactly as the author's instructions say: "put the
  SurvivalHUD folder into ~mods". The manager drops the outer folder of
  the archive (for example "SurvivalHUD 2846 1.5 …") by itself.
  If the archive simply contains .pak/.ucas/.utoc (at the root or in a
  folder), they go straight into ~mods.
  The manager asks you to choose only when the archive has real MUTUALLY
  EXCLUSIVE options (for example "weight x2" and "weight x5" that change
  the same game files). One option is already ticked.
  BEFORE installing, the manager looks inside the new mod and compares it
  with the installed ones. If it changes the same game files as an
  enabled mod, an "Attention, stalker!" window lets you install it,
  install it disabled (to decide later) or skip it.
  If the files have the same names as an installed mod's files, the
  manager compares the names: similar ones — it offers an update;
  different ones — it warns you that this may be another mod.
  When you install several mods at once, every question has a
  "Cancel everything" button that stops the remaining installs.
  For Nexus archives it fills in the name, version and page link itself.
  Installing the same mod again = an update (the old files are kept in
  a backup).
  .7z and .rar need 7-Zip or WinRAR installed (the manager finds them by
  itself). .zip is unpacked without them.

• SETS: save the current set of enabled mods and return to it in one
  click. "Disable all mods" — quickly check the vanilla game.

• Supports not only .pak but also UE4SS (the loader itself and Lua
  scripts), ASI plugins and well-known injected programs (ReShade,
  OptiScaler).

• Search looks at names and at the files inside mods: type, for example,
  "WeaponPrototypes" to see every mod that changes weapons.

• The "PLAY" button starts the game (Stalker2.exe).


HOW THE GAME DECIDES WHICH MOD WINS
-----------------------------------
Mods from ~mods are loaded alphabetically, and the number at the end of
the file name (Mod_2_P.pak, Mod_3_P.pak…) matters more than the alphabet.
If two mods contain the same game file, the version from the mod that
loads later is used. That is why many mods are named "zzz_…". The "Make
main" button simply renames the mod files (Mod_P.pak → Mod_2_P.pak) —
the contents do not change.

Note: the manager sees conflicts at the file level. If two mods edit
DIFFERENT files about the same thing (for example, both change damage,
but in different ways), it is not counted as a conflict — only the mod
descriptions can tell you about such cases.


FAQ
---
• How exactly is a mod disabled if it is not deleted?
  The manager does not open or edit anything inside the files. It only
  renames them: MyMod_P.pak → MyMod_P.pak.disabled (and the same for
  .utoc / .ucas). The game loads only files ending in .pak, so it simply
  does not see ".disabled". For the game it is the same as deleting, but
  the file stays in place, and enabling restores the old name.
  The exception is UE4SS scripts: for them the manager writes 0 or 1 next
  to the mod name in ue4ss\Mods\mods.txt (that is how UE4SS works).

• Can I turn mods on and off while the game is running?
  Better not. While the game is running, Windows usually does not allow
  renaming its files — the manager will warn you. Nothing breaks and the
  game will not crash, but changes only take effect the next time the
  game starts anyway. While the game is running, the button says "GAME
  IS RUNNING".

• Do I have to start the game through the manager?
  No. The manager just renames files on disk, and that stays forever.
  Disable a mod, close the manager — then start the game any way you
  like: shortcut, exe. The "PLAY" button is just for convenience.

• Why are there fewer mods in the list than files in ~mods?
  Because parts of one mod are now shown as one entry (.pak + .ucas +
  .utoc, NewContent/OverrideContent parts, a mod folder). No file has
  been deleted or renamed — it is only the list. You can see all files
  of a mod in its card ("Mod files").

• After enabling/disabling mods the game compiles shaders for a long time.
  The game does this, not the manager: it rebuilds its shader cache when
  the set of loaded files changes. Exactly the same would happen if you
  removed or added a mod by hand. From the second launch on the cache is
  ready and loading is fast again. Tip: change your mod set less often —
  in one batch rather than one mod between launches.


DELETING
--------
"Delete mod" sends the files to the Windows Recycle Bin — you can restore
them if needed. "Back up all mods" (the "More" menu) copies the ~mods,
LogicMods and UE4SS mods folders completely.


IF THE GAME IS INSTALLED IN "Program Files"
-------------------------------------------
Windows does not allow writing there without administrator rights. The
manager notices this and offers to restart as administrator.


IF THE WINDOW DOES NOT OPEN
---------------------------
Run Start_ModManager_debug.bat — a console with the error text opens.
Log: %LOCALAPPDATA%\STALKER2ModManager\log.txt
(paste this line into the Explorer address bar).


WHERE THE DATA IS STORED
------------------------
%LOCALAPPDATA%\STALKER2ModManager\
  mods.json  — names, descriptions, notes, categories, sets, language
  Backups\   — backups and old versions of updated mods
  cache\     — cache of .pak contents (safe to delete, it is rebuilt)
  log.txt    — log

Data from version 0.2 is moved over automatically on the first start.


LIMITATIONS
-----------
• If the mod author encrypted the .pak, the manager cannot show what is
  inside — you can still enable, disable and delete such a mod.
• The manager sees and can mod the Xbox / Game Pass version, but that
  version has to be started from the Xbox app.
• The manager works only with mod files. It does not touch the game's
  own files (pakchunk*.pak, global.utoc and so on).
