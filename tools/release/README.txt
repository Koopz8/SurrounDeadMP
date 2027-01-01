SurrounDead Co-op  -  v0.1.29-beta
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

Joiner, on the same network as the host:
  - Press F8 in the main menu. The mod finds the host and joins. If they're
    still loading in, it waits and joins when they're ready.
  - If Windows asks the host whether SurrounDead may use the network, the
    host has to allow it.

Joiner, somewhere else:
  - Over the internet the host either forwards UDP port 7777 on their router
    to their PC, or you both install a virtual LAN (Radmin VPN, ZeroTier,
    Tailscale...).
  - With a virtual LAN try F8 first, it may find the host by itself. If not,
    the host sees their IP on screen when they get in game and sends it to
    you: copy it (just the IP) and press F8 in the main menu.
  - Thrown out again and again on Hamachi? Try Radmin VPN. That fixed it for
    one pair of players.
  - With a forwarded port the host sends you their public IP instead. The one
    on their screen only works on their own network.
  - An IP that worked is remembered, so next time just press F8.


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
    boots, with a knife. If the joiner dies, they start fresh, same as
    single player.


KNOWN ISSUES
------------
  - Most of this has only been tested on one PC running two copies of the
    game. The first players on two PCs are finding bugs we can't see that
    way, so please report what breaks, with both players' UE4SS.log.
  - The joiner's character lives in the host's game, so it only comes back
    when joining that same host. No Steam invites yet.
  - If the host leaves, the joiner is sent back to the main menu.
  - The host can get stuck in a vehicle. Stand still and press F twice to
    get out, then please send us the host's log.


SETTINGS (config.txt)
---------------------
  join_ip=                 optional: who F8 joins when it can't find a host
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
