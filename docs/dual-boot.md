# Dual boot

This page covers `limen scan`, which prints Limine entries for the other systems in the firmware's boot entries. Setup of each distribution is in the [README](../README.md#setup).

To boot another system from Limine's menu, run

```sh
limen scan
```

It needs no root and writes nothing. It reads the firmware's boot entries and prints a Limine entry for each one that starts another system, in boot order. Paste the ones you want into limine.conf after the global options and outside limen's blocks, for example at the end of the file. Limine boots the first entry by default, so an entry pasted above limen's kernels block becomes the default. What you paste is yours, limen never touches it, and nothing keeps it in step with the firmware afterwards. `scan` leaves out the entry this boot came through (Limine itself), inactive entries, entries marked as applications rather than boot entries, and entries without a file path, such as the `UEFI:CD/DVD Drive` placeholders. `-v` lists what it skipped and why.

```
$ limen scan
/Windows Boot Manager
    comment: firmware entry Boot0000
    protocol: efi_boot_entry
    entry: Windows Boot Manager

/Fedora
    comment: firmware entry Boot0003
    protocol: efi
    path: guid(4f68bce3-e8cd-4db1-96e7-fbcaf984b709):/EFI/fedora/shimx64.efi
```

Windows gets `efi_boot_entry` and every other system gets `efi`. Loaded by Limine, Windows' boot manager starts after a program that the firmware measures into the TPM and Windows does not expect, so BitLocker can ask for its recovery key, and again after every Limine update. `efi_boot_entry` has the firmware start the boot manager itself, as it does without Limine, at the cost of one more firmware start. For other systems the direct load saves that restart. `--protocol efi` or `--protocol efi_boot_entry` prints the entries in that form whenever it can. An entry that `efi` cannot load still gets `efi_boot_entry`, with a warning under `--protocol efi`: one that is not on a GPT partition, since a `guid()` path cannot name it, or one whose path Limine cannot read, such as a path with a `#` or `${` in it.

Two things to know:

- `efi_boot_entry` needs Limine 11.0.0 or later, and Limine finds the entry by its name. Firmware entries with the same name therefore all boot the first one, whatever their comments say.
- Limine matches long file names by case on FAT, and the firmware's path is not always in the case on disk. For `efi` entries, mount the other system's ESP while scanning, so that `scan` can print the path as it is on disk. When the partition is not mounted, `scan` warns that it could not check the case.
