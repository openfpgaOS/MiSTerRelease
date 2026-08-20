Image-builder tooling vendored from openfpgaSDK
`src/sdk/platforms/mister` at commit `a408ddc`.

Files: mkgame.sh (builds a game's FAT image), mkimage.c + fatfs/ (the FAT
writer it compiles to .mkimage), validate-ini.sh (instance-ini checks).

The image layout is a contract with the openfpgaOS firmware. To take a newer
layout, re-copy these files from the SDK and update this note.
