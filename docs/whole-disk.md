# Whole disk: removing macOS

Some owners want Omarchy to be the only system on the internal disk. This is a destructive, one-way opt-in: macOS, its apps and its files are deleted, and the only way back is a DFU erase and restore. The removal is ported from Aurora Installer (`aurora-silicon/aurora-installer`, `macOS/docs/whole-disk.md`); this page describes what the Omarchy port does and does not do.

## Status

- **Switched off for now.** `MacOSRemoval.isEnabled` is `false`: `aura remove-macos` and Utilities → Remove macOS… refuse before reading anything. On the one real run, deleting macOS left Options at Recovery Assistant's “Your Mac has no volumes to recover.” with only Erase Mac (aurora-silicon/aurora-installer#423). The readiness checks below are that project's fix (its #422); they stay behind the switch until Options → Terminal is shown to authenticate after a removal on a real Mac.
- The Recovery half is here: `aura remove-macos [--dry-run]` and Utilities → Remove macOS… in the installation's paired Recovery.
- The Linux half is not. Nothing in Omarchy adds the freed space to the root file system yet, so after removal the space macOS had stays unallocated. Aurora's `aurora-whole-disk` refuses a root on dm-crypt, and Omarchy encrypts its root at first boot, so that tool cannot be reused unchanged.
- `aura remove-macos --dry-run` and `aura remove-macos` each ran once on one Mac (J700AP, system firmware 27.2, Recovery 26.6.2) from an ad hoc test build: every preflight check passed, the one macOS container was deleted and every kept partition verified. Utilities → Remove macOS…, the refusals and the interruption paths have not run on a real Mac; fixtures cover them.
- `diskutil` renumbers the partitions after the deletion: the Linux root that was `disk0s6` became the fifth entry. Nothing here depends on a partition's number; they are found by GPT UUID.

## What stays and what goes

Kept, always: Apple's iSC container (first partition), Apple's System Recovery container (last partition), this installation's startup container with its System, Data, Preboot and paired Recovery volumes, its EFI partition, the Linux partitions, other startup containers and anything that isn't APFS. Deleted: exactly one APFS container holding a full macOS, recognized by a System volume plus an Update volume. `diskutil apfs deleteContainer` deletes every volume in the container, so that container must hold exactly one macOS and nothing else: one System and one Data volume in the same volume group, and otherwise only macOS's own Preboot, Recovery, VM and Update volumes, each at most once. Anything else refuses (`MacOSRemoval.plan`).

## Owner first

With macOS gone, every later startup-security change needs an owner of the startup container, authenticated in its paired Recovery. The first enrollment uses the macOS owner, and that owner is deleted with macOS. The recovery account is optional in Omarchy's Recovery setup, but removal requires it to be `finalized` in its record, an APFS volume owner of the startup container's Data volume now, and its password must verify at the confirmation. When the account is missing or unfinished, removal stops before reading the disk and says what to do (`MacOSRemoval.ownerGate`); the app offers Create Recovery Account… when that form can open.

## Flow

Removal runs only in the installation's own paired Recovery. To get there: shut down, wait until the Mac is fully off, press and hold the power button in one press until “Loading startup options” appears, choose Options and run `/Volumes/Omarchy/aura` in Terminal. Options opens the Recovery of the default startup disk, so with macOS as the default, or after a press and release before the hold, it is another Recovery and the paired-Recovery gate refuses. Preflight, in order: paired-Recovery gate, owner record and ownership, Recovery readiness (`MacOSRemoval.requireRecoveryReady`: the startup container is out of its installing state, the four recovery metadata files under `Preboot/<group>/var/db/` are present and match the owner, the owner is an APFS volume owner of the startup Data volume, and that volume has a FileVault recovery key), this installation is the default startup disk, Find My and Activation Lock off (no `fmm-mobileme-token-FMM` in NVRAM and `activation_lock_status` from `system_profiler` not enabled; when either can't be read removal stops), one reading of the disk planned by `MacOSRemoval.plan`. A second startup container that has acquired an `Update` volume is recognized by its System volume markers and kept, not taken for another macOS. It prints the plan and the consequences, asks for the exact phrase `remove macos and all its data`, then the owner's password. Immediately before deletion the disk is read again and must equal the reviewed plan, and the partition is resolved once more by its GPT UUID. Then `diskutil apfs deleteContainer <partition UUID>` runs, the disk is read again, and every kept partition must be exactly where it was (`MacOSRemoval.verifyRemoved`). `--dry-run` stops after printing the plan.

After a verified deletion Recovery writes `aurora/whole-disk/removed.json` on the EFI partition: the removed partition's UUID and the freed extent, in the format Aurora's `aurora-whole-disk` reads. Nothing in Omarchy reads it yet; it is the hand-off for a later Linux-side claim.

## Choosing it in the installer

The installer in macOS can't remove macOS, so its choice between Alongside macOS and Single boot, a step shown before the plan, only records intent. Single boot has no size to choose: where macOS is shrunk to make room, the plan takes Omarchy's smallest size (the least to shrink, and the least to copy once macOS is gone) and says that Omarchy takes the whole disk after the removal; into existing free space it takes the largest. Going back to Alongside macOS restores the size the plan had. For Single boot the privileged helper writes `omarchy/single-boot` (`format=1`, `single-boot=1`) next to `omarchy/install.conf`, in the same authenticated, plan-bound write. `install.conf` keeps its three lines, so first boot never sees the choice. A Normal install writes no such file and removes one an earlier attempt left.

The file is a prompt, not a permission. When it is present, exact, and macOS has not been removed, Recovery asks about it at two moments. On its Restart button after the install: with no recovery account as the installation's owner yet, it offers to create the account first, because authorizing it in Startup Disk restarts the Mac and the removal can't follow in the same visit, and it says how to come back (Options, sign in with the macOS account, Utilities → Terminal, `/Volumes/<volume>/aura`: after that restart Recovery no longer opens Omarchy Installer by itself, and the account is only finished, and accepted at Recovery's sign-in, once the app has opened again); with an owner, it asks whether to remove macOS now. And when Recovery is opened again on an installation whose owner is set, it asks once at launch. Agreeing opens the same flow as Utilities → Remove macOS…, with every check and the typed phrase. Declining restarts, or goes on, with macOS kept. If the file could not be written, is missing or is malformed, Recovery asks nothing and the menu item remains.

## Interruptions

- Before `deleteContainer` nothing is written except the Recovery journal `Aurora/Recovery/State/whole-disk-removal.json`.
- If `deleteContainer` fails and the disk still equals the plan, the journal is removed: nothing changed.
- If it fails part way, running `aura remove-macos` (or Remove macOS…) again decides from the journal and a new reading (`MacOSRemoval.resume`): every other partition exactly as recorded and the macOS partition and container both still there means the deletion never started; both gone means it finished; anything else stops with the log.

## Tests

`Recovery/Tests/MacOSRemovalCheck.swift` (in `Recovery/test-all.sh`): planner, freed extent, record, review and verification, the confirmation phrase, the owner step, resume and the refusal cases on a fixture of a real M2 layout.
