SurrounDead Co-op  -  v0.1.11-beta
===================================

Two-player co-op for SurrounDead. One player hosts their save, a friend
joins it. This is a beta: expect rough edges, and keep a backup of your saves.


INSTALL (both players)
----------------------
1. Find the game folder: in Steam, right-click SurrounDead > Manage >
   Browse local files. Open  SurrounDead\Binaries\Win64
2. Extract everything in this zip into that Win64 folder, so that
   dwmapi.dll sits next to SurrounDead-Win64-Shipping.exe.
3. Start the game, then quit and start it once more. The first start sets
   co-op up: it turns off the game's Steam networking (which stops co-op
   from connecting since the November 2026 game update; Steam itself, the
   overlay and achievements stay on) and makes
   Win64\ue4ss\Mods\SurrounDeadCoop\config.txt
   If you press F7/F8 before restarting, the game tells you to restart.
   Still can't host? Add  -nosteam  in Steam > right-click SurrounDead >
   Properties > General > Launch Options.

Both players need the same version of the mod.

Already have UE4SS from another mod? Since the November 2026 game update
SurrounDead needs UE4SS 4.0 or newer (the one in this zip). Overwrite the
old files when asked; an older UE4SS stops loading any Lua mod.

To uninstall, delete dwmapi.dll and the ue4ss folder from Win64.


PLAYING
-------
Host:
  - In the main menu press F7, then Continue or Load your save as usual.
  - Your friend needs your IP address. On the same network use your local
    IP (192.168.x.x). Over the internet either forward UDP port 7777 on your
    router to your PC, or both install a virtual LAN (Radmin VPN, ZeroTier,
    Tailscale...) and use the IP it gives you.

Joiner:
  - Open ue4ss\Mods\SurrounDeadCoop\config.txt, set  join_ip=  to the
    host's IP and save it.
  - Wait until the host is in game, then press F8 in the main menu.


WHAT WORKS
----------
  - Both players in the same world, zombies chase and hurt both, and the
    joiner sees the same zombie attacks the host does (crawlers too)
  - Downed instead of dead: stand or crouch next to your downed partner for
    5 seconds to revive them. 60 seconds to bleed out. If both of you go
    down, it's game over for real.
  - A joiner who dies respawns next to the host after 10 seconds
  - Time of day and weather match for both players
  - Sleeping: time only skips to morning once both players are in bed
  - Clothing and gear show up on the other player
  - Doors opened by either player open for both
  - Both players can drink from wells
  - Both players can search loot containers, pick up items off the ground,
    open lockpick safes and tool lockers
  - Both players can build, and both see what the other built
  - Both players can drive vehicles
  - Joiners can talk to traders and quest givers and use their own shop
  - World quests start for both players, and quest rewards reach both
  - Generators either player turns on are on for both
  - The co-op tutorial: the host starts the tutorial, the joiner joins it
  - Friendly fire is off (friendly_fire=true in config.txt to turn it on)
  - The host's game keeps the joiner's character (inventory, clothes,
    health) for next time. A first-time joiner starts in a shirt, jeans and
    boots. If the joiner dies, they start fresh, same as single player.


KNOWN ISSUES
------------
  - Some movement stutter on the joiner's side. Lower graphics settings help.
  - Everything above has been tested on one PC running two copies of the
    game, not yet by two people on two PCs. Please report what breaks.
  - The joiner's character lives in the host's game, so it only comes back
    when joining that same host. Joining needs the host's IP, no Steam
    invites yet.
  - If the host leaves, the joiner is sent back to the main menu.


SETTINGS (config.txt)
---------------------
  join_ip=127.0.0.1        who F8 joins
  friendly_fire=false      can players hurt each other
  bleed_out_seconds=60     time before a downed player dies
  revive_seconds=5         how long a revive takes
  joiner_saves=true        host keeps joiners' characters between sessions
  debug=false              extra logging for bug reports


BUG REPORTS
-----------
Please send the log from ue4ss\Mods\SurrounDeadCoop\  (sdmp_host.log or
sdmp_client.log) and ue4ss\UE4SS.log, and say what happened right before.
Setting debug=true first makes the logs much more useful.


CREDITS
-------
Mod by Koop. Runs on UE4SS (https://github.com/UE4SS-RE/RE-UE4SS, MIT
licence, included in this download). This is an unofficial fan mod and
isn't affiliated with the makers of SurrounDead.
