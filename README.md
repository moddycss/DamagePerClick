# DamagePerClick

A World of Warcraft: Forever addon that shows the expected (non-crit) numbers of
every spell directly on your action bar buttons and in their mouseover tooltip.

- Instant damage, total damage (instant + DoT), DPS, damage per Mana/Rage/Energy
- Instant healing, total healing, HPS, healing per resource
- Mana gained (Evocation, mana gems, Life Tap ...)
- Bonus from spell power / healing power
- Scales with your spell power and healing power, and with the target's level-based resistance

Every number can be turned on/off separately for the action button and the
tooltip. Open the settings from the addon compartment by the minimap or with
`/dpc config`. `/dpc debug` prints the full calculation for each spell on your bars.

## Install
Copy the `DamagePerClick` folder to `World of Warcraft\_forever_\Interface\AddOns\`.

## Versioning
`WoWpatch.Release.Major.Minor`. Work in progress lives on the `dev` branch;
`main` only gets approved releases.

## License
MIT
