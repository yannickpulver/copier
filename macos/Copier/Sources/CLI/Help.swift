extension CommandLineTool {
    static let help = """
        copier: back up memory cards and sync folders, with the settings of the Copier app.

        backup and sync only show what they would do until you add --run.
        Copier copies and verifies. It never deletes anything from the card or a source folder.

        COMMANDS
          cards                      Cards that are inserted
          locations                  Where Copier looks for existing backups, and where it backs up to
          folders [<destination>]    Folders that exist at a destination
          scan [<card>]              What is new on a card, per day
          backup [<card>]            Copy new files into one folder per day
          sync <folder>...           Copy what a target folder is missing
          eject [<card>]             Eject a card
          log [--last <n>]           The files copied last
          settings                   Show or change the settings
          nas                        Test the NAS, list its folders, or forget it
          version

        <card> is a name, a path or any folder. It can be left out when one card is inserted.
        --json prints JSON (not for eject and changes to settings). Warnings and progress go to stderr.
        Exit codes: 0 done, 1 failed, 2 wrong usage, 130 cancelled.

        SCAN AND BACKUP
          (default)                  Days that have a folder at any saved destination go there,
                                     new folders to the selected one
          --to <folder>              Everything goes here: a path, or the name of a saved destination
          --skip <location>          Leave out a check location this time
          --skip-check               Treat every file as new
          --jpgs-of-raws, --no-jpgs-of-raws
                                     Whether JPGs count as new when their RAW is backed up

        SCAN
          --files                    List every file

        BACKUP: WHICH FILES
          (default)                  Every photo and video that is not backed up
          --all                      The same plus files that are not media
          --days <day>,<day>         Only these days, e.g. 2026-12-20
          --none                     Start with nothing, then add --include
          --include <pattern>        Add files by name or path, e.g. "*.MOV" (also backed-up ones)
          --exclude <pattern>        Leave files out

        BACKUP: WHICH FOLDERS
          --title [<day>=]<title>    New folder "<date> - <title>"; without a day, for all days
          --name [<day>=]<name>      Folder with exactly this name, new or existing
          --folder [<day>=]<name>    Add to an existing folder at the destination
          --join <day>,<day>         Put days into one folder; "all" joins every selected day
          --separate <day>           New folder instead of continuing the last backup's
          --split <day>              One folder per block (30 minutes without a photo);
                                     name the blocks <day>#1, <day>#2 in --title and --folder
          --merge <day>              Undo a split that came from folders on the card
          --camera-subfolders, --no-camera-subfolders
          --eject                    Eject the card when every file was copied
          --run                      Copy

        SYNC
          --to <folder>              Target folder
          --append-name, --no-append-name
                                     Sync into <target>/<source name>, or right into the target
          --replace                  Overwrite files the target has with another size
          --no-tags                  Leave Finder tags alone
          --files                    List every file to copy
          --run                      Copy

        SETTINGS
          settings set <key> <value>
              destination, date-format, separator, camera-subfolders, jpgs-of-raws, sync-target,
              sync-append-name, appearance, open-on-card-insert, nas-host, nas-port, nas-user,
              nas-https, nas-password (an op:// reference, or - for stdin)
          settings add|remove destination|check-path|nas-folder <value>
              --fallback             With check-path: only used when the NAS is offline
          nas test | nas folders [<path>] | nas remove

        EXAMPLES
          copier scan --json
          copier backup --to /Volumes/SSD/Photos --title "2026-12-20=Paris"
          copier backup --days 2026-12-20,2026-12-21 --join all --title Paris --run --eject
          copier sync "/Volumes/SSD/Photos/2026.12.20 - Paris" --to /Volumes/nas/Photos --append-name --run
        """
}
