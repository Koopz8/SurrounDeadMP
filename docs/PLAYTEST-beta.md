# Beta hand playtest: combat and crafting on the joiner

These two can't be scripted (melee needs real mouse input, crafting needs
clicks in the joiner's inventory). About 10 minutes. Everything else is
covered by `tools\sdmp.ps1 suite`.

Game is UE 5.6 since the 2026-11-19 update and needs UE4SS v4.0.0
(`tools/UE4SS-v4.0.0.zip`, settings `MinorVersion = 6`). v3.0.1 dies at
startup waiting for `DynamicClass`.

## 1. Combat (joiner hits a zombie)

    powershell -ExecutionPolicy Bypass -File tools\sdmp.ps1 test combat -Stay

The test arms the joiner and freezes a zombie in front of it. Then in the
**right-hand (joiner) window**:

1. Press **4** (melee). Hold **right mouse**, click **left mouse** a few times.
2. Press **3** (sidearm). Hold right mouse to aim, click to shoot.
3. Press Escape in that window to free the mouse, close both windows.

Then read the results:

    powershell -ExecutionPolicy Bypass -File tools\sdmp.ps1 logs "CB RESULT|CBDMG"

Pass if: the zombie's health drops (`CB RESULT joiner hurts a zombie: health A -> B`
with B < A), and the XP line shows the **joiner's** XP going up, not the host's.
Also say whether hits looked right on both screens (swing, blood, death).

## 2. Crafting (joiner crafts one item)

    powershell -ExecutionPolicy Bypass -File tools\sdmp.ps1 test door -Stay

(Any test with `-Stay` works; it just gets both players in-world.)

In the joiner window: open the inventory (Tab), go to the crafting tab, pick
any recipe you have materials for (bandage or rag is easiest), craft it.

    powershell -ExecutionPolicy Bypass -File tools\sdmp.ps1 logs "CR:"

Pass if: the host logs `CR: craft request on the host from ...` and the joiner
logs `CR: host answered my craft: success=true`, the materials are gone, and
the item is in the joiner's inventory. If the crafting tab ignores clicks on
the joiner, note that: it was seen over remote control before and is
unknown for real players.

## 3. Clothes look right (quick visual)

The automated `cloth` test checks the meshes; this is the eyeball check.
In any `-Stay` run, on the joiner: pick up and wear a jacket, pants and
boots, then take one off.

Pass if: both windows show the joiner wearing them (no bare skin poking
through, nothing doubled), and after taking one off it's gone on both.

## 4. Shared quests and quest givers

In a `-Stay` run (or `test quest -Stay`, which starts a bounty for you):

- Pass if the "Quest started" popup and the quest tracker show on both
  screens, and the compass/map marker shows for both. Open the journal (J) on
  both players.
- Let the joiner finish it (for a classified container: the joiner loots
  it). Pass if it completes for both.
- On the joiner, walk to the settlement officer and press E. Pass if the
  dialogue opens and you can pick options. (Quests from dialogue stay
  personal for now.)

## 5. Tutorial together, then the valley

Use two real copies (tools\playtest.bat without -sdmpplaytest, or two PCs).

- Host: F7 in the main menu, then press the Tutorial button. The host's game
  loads the tutorial twice; the second load is co-op reopening it so others
  can join. Joiner: F8. Pass if both are in the tutorial and both see the
  floating tutorial signs.
- Walk the tutorial together: the knife, the zombies, the radiation mask, the
  bunker note. Note anything that only works for the host.
- Host: leave through the pause menu (Main Menu) or the end-of-tutorial spot.
  Pass if the joiner sees "The host changed maps - rejoining..." and is back
  in the host's game once the host presses Continue or New Game.

## 6. Traders, quest givers, generators (as the joiner)

1. Joiner walks to a settlement trader (e.g. the supplies trader) and presses
   F. The dialogue should open on the joiner's screen only.
2. Pick "What are you selling?". The shop opens on the joiner's screen; the
   host's screen stays as it was.
3. Joiner buys one cheap item and sells one item. Check the joiner's money
   and inventory change, and the item is still there after both players
   rejoin.
4. Joiner talks to the settlement officer (needs 2,500 cash for intel). The
   bounty should show for both players.
5. Generators, both ways. Host turns on a power generator (needs gas and
   the police generator key) or a lab generator: within about 10 seconds the
   joiner should hear it and see the lights (lab: the lights and the sliding
   doors). Then the other way: the joiner turns one on and the host sees it.
6. Joiner picks a lockpick safe (needs lockpicks) and opens a tool locker
   (needs the tool). The loot window should show items, and the host should
   see the container as already searched.
7. Ice-cream truck: find it on the host's map and check it stands in the same
   place on the joiner's screen (each PC used to put it somewhere else). Then
   the joiner talks to it and buys something.
8. Sleeping (at night, after 19:30): the host lies down in a sleeping bag.
   The Sleep button should be gone and the screen says it's waiting for the
   partner; time keeps going. Then the joiner lies down: within a few seconds
   both screens go to morning (6:30) and both sleep screens close. Also try
   Don't sleep on one side, then lie down again.
9. First join and stacking: a friend who has never joined before should spawn
   in a shirt, jeans and boots on both screens. They pick up two of the same
   thing (two rags, or ammo when they already carry some): the second should
   stack onto the first, and the item should disappear from the ground on both
   screens.

## Report back

For each: pass / fail, and anything odd you saw. The logs stay in
`research\stage\runs\<time>-<test>\`.
