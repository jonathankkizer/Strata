## 0.7.0

### New
- Strata updates itself. Updates download in the background and are installed when you quit, or straight away from the button in the title bar. Your windows and tabs come back where they were, and transfers are left to finish first.
- Sign in without Terminal. Sign In… opens your browser and Strata carries on by itself afterwards, and asks for the code when an AWS role needs one.
- Connect with a key instead of a command-line tool: an Azure account key, SAS or connection string, or S3 access keys. Each is tried before it’s saved, and kept in your Keychain.
- Azure accounts from every directory you’re signed in to are listed, and each stays with the sign-in that opened it.
- What’s New in the Help menu.

### Fixed
- The General and Updates panes in Settings opened too short to show everything in them.

## 0.6.1

### Fixed
- The second pane no longer opens blank in Columns view.
- With two panes open, each has a header with its account’s name and a close button.
- In a narrow pane, Columns view scrolls to the contents of the folder you’re in.
- Icons, names and buttons line up in the Transfers list, and a long name no longer hides the icon.

## 0.6.0

### New
- A new icon: a bucket filled with strata.
- Two panes side by side (⌘\), each with its own account. Copy between them by dragging or with File ▸ Copy to Other Pane.
- New Folder (⇧⌘N) and Rename (Return).
- Copy files and folders between folders, buckets and accounts, by copy and paste or by dragging.
- Download whole folders, including by dragging them to the Finder.
- Temporary links that last an hour, a day or a week.
- Services compatible with S3, such as MinIO, Cloudflare R2 and Backblaze B2.
- Back and Forward buttons in the toolbar, Cancel All for transfers, and transfer speed with time left.
- Copy Name, Copy Path and Copy URL in the Edit menu. Changes to favorites can be undone.

### Safer transfers
- Uploading onto something that already exists asks first: Keep Both, Replace, Skip or Cancel.
- S3 uploads that failed at the very last step are no longer reported as finished.
- A file that changes while it’s uploading is no longer saved half old and half new, and a resumed download can’t join two versions of a file.
- Downloads never replace a file without asking, and are marked as downloaded from the internet, like Safari’s.
- Sign-in tokens are no longer written to Strata’s cache on disk. The old cache is removed the first time you open this version.

### Fixed
- An account that answers slowly can’t fill a window that has moved on to another.
- Sorting and refreshing keep the same items selected, and the inspector follows them.
- A failed connection offers Try Again, and error messages say what went wrong.
- Large folders appear as they load, and big uploads and deletes are faster.
- Many smaller fixes to Columns, Quick Look, the sidebar, VoiceOver and Settings.

## 0.5.2

### New
- The inspector is laid out like the Finder’s preview pane: a large icon, the name and kind flush left, and rows with the label on the left and the value on the right.
- Show More in the inspector adds the exact size, content type, blob type and ETag. Strata remembers whether it’s open.
- Quick Look, Download and Download To… buttons at the bottom of the inspector.

### Fixed
- Files stored as `application/octet-stream` are described by their extension, so a .csv reads as a CSV in the inspector and the Kind column.

## 0.5.1

### Fixed
- With the inspector open, the window could no longer be made taller than the toolbar. It resizes normally again.

## 0.5.0

### New

- **Transfers window.** Window ▸ Transfers (⌥⌘L) keeps the transfer list open in its own window. The Dock icon shows how many transfers are running and how far along they are, and you get a notification when a batch finishes while Strata is in the background. Settings ▸ General can turn that off.
- **Retry picks up where it stopped.** A failed upload or download carries on from the last part that made it, instead of sending everything again.
- **Find (⌘F).** Filters the folder you’re looking at by name.
- **Multiple selection in Columns**, and you can drop files into any column or onto a folder row in either view.
- **Windows and tabs reopen where they were**, each with its own account and folder ("Reopen windows and tabs on launch" in Settings).
- Settings ▸ Accounts, for pointing Strata at an Azure or AWS CLI it can’t find on its own.

### Fixed

- On a regular Azure account, deleting a folder could also delete a file with the same name as the folder.
- S3 keys with leading or trailing spaces were shown and acted on without them.
- Stopping a large S3 upload didn’t abort it, so its parts kept costing money. Uploads over about 78 GB failed at the end.
- Busy or dropped connections now retry with backoff instead of failing the transfer.
- Sign-in problems explain themselves (a missing CLI, an expired `az login` or SSO session) instead of showing "error 0". S3 permission errors no longer mention Azure roles.
- Refresh keeps your selection and scroll position, and sorting in Columns no longer collapses the open folders.
- The delete sheet won’t offer to delete a folder it couldn’t list.
- Smaller things: Try Again on errors, dropping files onto an empty folder, Escape in sheets, Help opens the README, a Kind column in the list, relative dates, and a visible edge on the inspector.
